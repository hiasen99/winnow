import SwiftUI
import AppKit

// MARK: - Layout

/// Where everything sits in the timeline area (view points, y down).
struct TLLayout {
    var width: CGFloat
    var height: CGFloat
    var start: Double          // first visible second (output time)
    var vd: Double             // visible seconds
    var hasClipsLane: Bool
    var clipRows: Int = 1
    /// inside a clip the lane under the picture shows its captions (on the full recording: the words)
    var capsMode: Bool = false
    /// inside a clip with follow popups: a lane for them above the picture
    var popupsLane: Bool = false
    /// inside a clip with pictures laid over it: a lane for them just above the picture
    var imagesLane: Bool = false

    static let popupsH: CGFloat = 20
    static let imagesH: CGFloat = 22
    static let rulerH: CGFloat = 22
    static let clipRowH: CGFloat = 15
    var clipsH: CGFloat { CGFloat(clipRows) * Self.clipRowH + 4 }
    static let wordsH: CGFloat = 20
    static let captionsH: CGFloat = 34
    var wordsLaneH: CGFloat { capsMode ? Self.captionsH : Self.wordsH }
    static let scrollH: CGFloat = 12

    var rulerY: CGFloat { 0 }
    var clipsY: CGFloat { Self.rulerH }
    var popupsY: CGFloat { Self.rulerH + 1 }
    var imagesY: CGFloat { Self.rulerH + 1 + (popupsLane ? Self.popupsH + 2 : 0) }
    /// the lanes above the picture inside a clip (popups, pictures)
    var overLanesH: CGFloat { (popupsLane ? Self.popupsH + 2 : 0) + (imagesLane ? Self.imagesH + 2 : 0) }
    var videoY: CGFloat { Self.rulerH + (hasClipsLane ? clipsH + 2 : (overLanesH > 0 ? overLanesH + 1 : 2)) }
    var videoH: CGFloat { max(40, min(84, (height - videoY - Self.scrollH - wordsLaneH) * 0.5)) }
    var wordsY: CGFloat { videoY + videoH + 3 }
    var audioY: CGFloat { wordsY + wordsLaneH + 3 }
    var audioH: CGFloat { max(20, height - Self.scrollH - 3 - audioY) }
    var scrollY: CGFloat { height - Self.scrollH }

    var spp: Double { vd / Double(max(1, width)) }
    func x(_ t: Double) -> CGFloat { CGFloat((t - start) / vd) * width }
    func t(_ x: CGFloat) -> Double { start + Double(x / max(1, width)) * vd }
}

enum TLZone { case ruler, clips, popups, images, video, words, audio, scroller }

extension TLLayout {
    func zone(_ y: CGFloat) -> TLZone {
        if y >= scrollY - 1 { return .scroller }
        if y < Self.rulerH { return .ruler }
        if hasClipsLane && y < videoY { return .clips }
        if popupsLane && y < (imagesLane ? imagesY - 1 : videoY) { return .popups }
        if imagesLane && y < videoY { return .images }
        if y < wordsY - 1 { return .video }
        if y < audioY - 1 { return .words }
        return .audio
    }
}

/// Mouse position while hovering (kept outside SwiftUI state so hovering doesn't redraw the whole timeline).
final class TLHover: ObservableObject {
    @Published var x: CGFloat? = nil
}

// MARK: - Timeline panel

/// The full-width timeline at the bottom of the window: ruler with markers, the clips on the full
/// recording, the picture track (filmstrip, camera colours, blocks you can trim by their edges),
/// the words, and the sound. Modelled on Final Cut's timeline.
struct TimelinePanel: View {
    @ObservedObject var model: ProjectModel
    @ObservedObject var thumbs: ThumbCache
    @AppStorage("waveEachSource") var each = false
    @State private var hover = TLHover()

    @State private var dragMode: DragMode = .none
    @State private var dragAnchor: Double = 0
    @State private var dragStartX: CGFloat = 0
    @State private var scrollGrab: Double = 0
    @State private var capPending: (id: UUID, mode: CaptionDrag.Mode, t: Double)? = nil
    @State private var popPending: (id: UUID, mode: CaptionDrag.Mode, t: Double)? = nil
    @State private var imgPending: (id: UUID, mode: CaptionDrag.Mode, t: Double)? = nil
    @State private var movePending: (segment: Int, t: Double)? = nil
    enum DragMode { case none, scrub, select, trim, scroll, capPending, capDrag, popPending, popDrag, imgPending, imgDrag, movePending, moveBlock }

    var engine: PlayerEngine { model.engine }

    var body: some View {
        VStack(spacing: 0) {
            TimelineToolbar(model: model, engine: model.engine)
                .padding(.horizontal, 12).padding(.vertical, 6)
            Divider()
            GeometryReader { g in
                let L = layout(g.size)
                let tiles = filmstrip(L)
                let columns = max(10, Int(L.width / 2))
                let lanes = model.waveform(columns: columns, each: each, from: L.start, to: L.start + L.vd)
                ZStack(alignment: .topLeading) {
                    Canvas { ctx, size in draw(ctx, L, tiles: tiles, lanes: lanes, columns: columns) }
                    PlayheadOverlay(model: model, engine: model.engine, hover: hover, L: L)
                        .allowsHitTesting(false)
                    TimelineMouse(
                        onDown: { p, e in down(p, e, L) },
                        onDrag: { p in dragged(p, L) },
                        onUp: { p, e in up(p, e, L) },
                        onMove: { p in moved(p, L) },
                        onExit: { hover.x = nil; engine.endSkim() },
                        onScroll: { e, p in scrolled(e, p, L) },
                        onMagnify: { m, p in model.zoomTimeline(by: 1 + Double(m), around: L.t(p.x)) },
                        onMenu: { p in menu(p, L) },
                        cursor: { p in cursor(p, L) }
                    )
                }
                .clipped()
            }
        }
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.35))
        .onChange(of: model.selectedClipID) { _, _ in hover.x = nil }
    }

    func layout(_ size: CGSize) -> TLLayout {
        let d = model.tlDuration
        let vd = d / max(1, model.tlZoom)
        let start = max(0, min(model.tlStart, d - vd))
        let rows = model.selectedClip == nil ? clipRows().count : 1
        return TLLayout(width: max(1, size.width), height: max(1, size.height), start: start, vd: max(0.001, vd),
                        hasClipsLane: model.selectedClip == nil && !model.project.clips.isEmpty, clipRows: max(1, rows),
                        capsMode: model.selectedClip != nil, popupsLane: !(model.selectedClip?.popups ?? []).isEmpty,
                        imagesLane: !(model.selectedClip?.images ?? []).isEmpty)
    }

    /// Clips on the full recording stacked so overlapping ones don't cover each other (up to 3 rows).
    func clipRows() -> (count: Int, row: [UUID: Int]) {
        var ends: [Double] = []
        var row: [UUID: Int] = [:]
        for c in model.project.clips.sorted(by: { $0.start < $1.start }) {
            if let k = ends.firstIndex(where: { $0 <= c.start + 0.01 }) { ends[k] = c.end; row[c.id] = k }
            else if ends.count < 3 { ends.append(c.end); row[c.id] = ends.count - 1 }
            else { let k = ends.indices.min { ends[$0] < ends[$1] }!; ends[k] = max(ends[k], c.end); row[c.id] = k }
        }
        return (ends.count, row)
    }

    // MARK: hit testing

    /// The block edge under the mouse (within 6 pt), choosing the side the mouse is on.
    func edge(at p: CGPoint, _ L: TLLayout) -> TrimEdge? {
        guard model.selectedClip != nil, L.zone(p.y) == .video else { return nil }
        let segs = model.tlSegments
        var best: (TrimEdge, CGFloat)? = nil
        for (k, s) in segs.enumerated() {
            for (side, t) in [(TrimSide.start, s.outStart), (TrimSide.end, s.outEnd)] {
                let ex = L.x(t)
                let d = abs(p.x - ex)
                guard d <= 6 else { continue }
                // at a join, the block on the mouse's side wins
                let onSide = side == .start ? p.x >= ex - 1 : p.x <= ex + 1
                let score = d - (onSide ? 10 : 0)
                if best == nil || score < best!.1 { best = (TrimEdge(segment: k, side: side), score) }
            }
        }
        return best?.0
    }

    /// The selected block under the mouse (away from its edges): it can be dragged to a new place.
    func selectedBlock(at p: CGPoint, _ L: TLLayout) -> Int? {
        guard L.zone(p.y) == .video, let k = model.selectedSegmentIndex else { return nil }
        let s = model.tlSegments[k]
        let xa = L.x(s.outStart), xb = L.x(s.outEnd)
        return p.x > xa && p.x < xb ? k : nil
    }

    func marker(at p: CGPoint, _ L: TLLayout) -> Marker? {
        guard p.y < TLLayout.rulerH + 2 || L.zone(p.y) == .video else { return nil }
        return model.markersOnTimeline().first { abs(L.x($0.1) - p.x) <= 5 }?.0
    }

    /// A grabbed frame's camera (or the thumbnail's picture) on the ruler.
    func grab(at p: CGPoint, _ L: TLLayout) -> (master: Double, out: Double)? {
        guard L.zone(p.y) == .ruler, p.y >= TLLayout.rulerH - 13 else { return nil }
        return model.grabsInView.min { abs(L.x($0.out) - p.x) < abs(L.x($1.out) - p.x) }.flatMap { abs(L.x($0.out) - p.x) <= 6 ? $0 : nil }
    }
    func thumbMark(at p: CGPoint, _ L: TLLayout) -> Double? {
        guard L.zone(p.y) == .ruler, p.y >= TLLayout.rulerH - 13, let c = model.selectedClip, c.thumbnail?.time != nil, c.thumbnail?.source == .clip else { return nil }
        let o = model.thumbnailOutTime(c)
        return abs(L.x(o) - p.x) <= 6 ? o : nil
    }

    func clip(at p: CGPoint, _ L: TLLayout) -> Clip? {
        guard L.hasClipsLane, L.zone(p.y) == .clips else { return nil }
        let t = L.t(p.x)
        let rows = clipRows().row
        let r = Int((p.y - L.clipsY - 2) / TLLayout.clipRowH)
        return model.project.clips.last { t >= $0.start && t <= $0.end && rows[$0.id] == r }
            ?? model.project.clips.last { t >= $0.start && t <= $0.end }
    }

    /// The caption under the mouse, and whether it's an edge (re-time) or the middle (move).
    func caption(at p: CGPoint, _ L: TLLayout) -> (item: CaptionItem, mode: CaptionDrag.Mode)? {
        guard L.capsMode, L.zone(p.y) == .words else { return nil }
        let items = model.captionItems
        var best: (CaptionItem, CaptionDrag.Mode, CGFloat)? = nil
        for it in items {
            let xa = L.x(it.start), xb = L.x(it.end)
            guard p.x >= xa - 5, p.x <= xb + 5 else { continue }
            let w = xb - xa
            let edgeTol: CGFloat = w < 18 ? 3 : 6
            var mode = CaptionDrag.Mode.move
            var score: CGFloat = 100
            if abs(p.x - xa) <= edgeTol { mode = .start; score = abs(p.x - xa) }
            else if abs(p.x - xb) <= edgeTol { mode = .end; score = abs(p.x - xb) }
            else if p.x > xa && p.x < xb { mode = .move; score = 50 }
            else { continue }
            if best == nil || score < best!.2 { best = (it, mode, score) }
        }
        return best.map { ($0.0, $0.1) }
    }

    /// The popup under the mouse on the popups lane, and whether it's an edge (re-time) or the middle (move).
    func popupHit(at p: CGPoint, _ L: TLLayout) -> (id: UUID, mode: CaptionDrag.Mode)? {
        guard L.popupsLane, L.zone(p.y) == .popups else { return nil }
        var best: (UUID, CaptionDrag.Mode, CGFloat)? = nil
        for pp in model.clipPopups {
            let sp = model.popupSpan(pp)
            let xa = L.x(sp.start), xb = L.x(sp.end)
            guard p.x >= xa - 5, p.x <= xb + 5 else { continue }
            let edgeTol: CGFloat = xb - xa < 18 ? 3 : 6
            var mode = CaptionDrag.Mode.move, score: CGFloat = 50
            if abs(p.x - xa) <= edgeTol { mode = .start; score = abs(p.x - xa) }
            else if abs(p.x - xb) <= edgeTol { mode = .end; score = abs(p.x - xb) }
            else if !(p.x > xa && p.x < xb) { continue }
            if pp.id == model.selectedPopup { score -= 1 }
            if best == nil || score <= best!.2 { best = (pp.id, mode, score) }
        }
        return best.map { ($0.0, $0.1) }
    }

    /// The picture under the mouse on the pictures lane, and whether it's an edge (re-time) or the middle (move).
    func imageHit(at p: CGPoint, _ L: TLLayout) -> (id: UUID, mode: CaptionDrag.Mode)? {
        guard L.imagesLane, L.zone(p.y) == .images else { return nil }
        var best: (UUID, CaptionDrag.Mode, CGFloat)? = nil
        for o in model.clipImages {
            let sp = model.imageSpan(o)
            let xa = L.x(sp.start), xb = L.x(sp.end)
            guard p.x >= xa - 5, p.x <= xb + 5 else { continue }
            let edgeTol: CGFloat = xb - xa < 18 ? 3 : 6
            var mode = CaptionDrag.Mode.move, score: CGFloat = 50
            if abs(p.x - xa) <= edgeTol { mode = .start; score = abs(p.x - xa) }
            else if abs(p.x - xb) <= edgeTol { mode = .end; score = abs(p.x - xb) }
            else if !(p.x > xa && p.x < xb) { continue }
            if o.id == model.selectedImage { score -= 1 }
            if best == nil || score <= best!.2 { best = (o.id, mode, score) }
        }
        return best.map { ($0.0, $0.1) }
    }

    func word(at p: CGPoint, _ L: TLLayout) -> TLWord? {
        let t = L.t(p.x)
        return model.tlWords().first { t >= $0.start - L.spp * 2 && t <= $0.end + L.spp * 2 }
    }

    func cursor(_ p: CGPoint, _ L: TLLayout) -> NSCursor {
        if dragMode == .moveBlock { return .closedHand }
        if dragMode == .trim || edge(at: p, L) != nil { return .resizeLeftRight }
        if selectedBlock(at: p, L) != nil { return .openHand }
        if dragMode == .capDrag, let d = model.captionDrag { return d.mode == .move ? .closedHand : .resizeLeftRight }
        if dragMode == .popDrag, let d = model.popupDrag { return d.mode == .move ? .closedHand : .resizeLeftRight }
        if let h = popupHit(at: p, L) { return h.mode == .move ? .openHand : .resizeLeftRight }
        if dragMode == .imgDrag, let d = model.imageDrag { return d.mode == .move ? .closedHand : .resizeLeftRight }
        if let h = imageHit(at: p, L) { return h.mode == .move ? .openHand : .resizeLeftRight }
        if let c = caption(at: p, L) { return c.mode == .move ? .openHand : .resizeLeftRight }
        switch L.zone(p.y) {
        case .ruler: return marker(at: p, L) != nil || grab(at: p, L) != nil || thumbMark(at: p, L) != nil ? .pointingHand : .resizeLeftRight
        case .clips: return clip(at: p, L) != nil ? .pointingHand : .arrow
        case .scroller: return .openHand
        default: return .arrow
        }
    }

    // MARK: mouse

    func clampT(_ t: Double) -> Double { max(0, min(model.tlDuration, t)) }

    func down(_ p: CGPoint, _ e: NSEvent, _ L: TLLayout) {
        let t = clampT(L.t(p.x))
        dragStartX = p.x
        dragMode = .none
        engine.endSkim()
        let zone = L.zone(p.y)
        if zone == .scroller {
            let d = model.tlDuration
            let a = CGFloat(L.start / d) * L.width, b = CGFloat((L.start + L.vd) / d) * L.width
            if p.x >= a && p.x <= b { scrollGrab = Double(p.x - a) / Double(L.width) * d }
            else { scrollGrab = L.vd / 2; scrollTo(p.x, L) }
            dragMode = .scroll
            return
        }
        if let mk = marker(at: p, L), zone == .ruler {
            if e.clickCount == 2 { model.askRenameMarker(mk) } else if let o = model.outputTime(mk.time) { engine.seek(o) }
            return
        }
        if zone == .ruler, let g = grab(at: p, L) { engine.pause(); engine.seek(g.out); return }
        if zone == .ruler, let o = thumbMark(at: p, L) { engine.pause(); engine.seek(o); return }
        if zone == .ruler { dragMode = .scrub; engine.scrub(t); return }
        if zone == .popups {
            if let hit = popupHit(at: p, L) {
                model.tlSel = nil
                model.selectedCaption = nil
                model.selectPopup(hit.id)
                popPending = (hit.id, hit.mode, t)
                dragMode = .popPending
            } else {
                model.selectPopup(nil)
            }
            return
        }
        if zone == .images {
            if let hit = imageHit(at: p, L) {
                model.tlSel = nil
                model.selectedCaption = nil
                model.selectImage(hit.id)
                imgPending = (hit.id, hit.mode, t)
                dragMode = .imgPending
            } else {
                model.selectImage(nil)
            }
            return
        }
        if zone == .clips {
            if let c = clip(at: p, L) {
                if e.clickCount == 2 { model.select(clip: c.id) }
                else { engine.seek(c.start); model.tlSel = c.start...c.end }
            }
            return
        }
        if L.capsMode, zone == .words {
            if let hit = caption(at: p, L) {
                let it = hit.item, mode = hit.mode
                model.tlSel = nil
                model.selectedCaption = it.id
                if e.clickCount == 2 {
                    engine.seek(it.start)
                    model.editingCaption = it.id
                    return
                }
                capPending = (it.id, mode, t)
                dragMode = .capPending
                return
            }
            model.selectedCaption = nil
        }
        if let ed = edge(at: p, L) {
            dragMode = .trim
            model.beginTrim(ed, x: p.x, secondsPerPixel: L.spp)
            return
        }
        // the selected block: drag it to a new place in the clip (a click without dragging works as before)
        if !e.modifierFlags.contains(.shift), let k = selectedBlock(at: p, L) {
            movePending = (k, t)
            dragMode = .movePending
            return
        }
        if zone == .words, e.clickCount == 2, let w = word(at: p, L) {
            model.selection = w.index...w.index
            model.beginEditingText()
            return
        }
        dragMode = .select
        if e.modifierFlags.contains(.shift), let sel = model.tlSel {
            dragAnchor = abs(t - sel.lowerBound) > abs(t - sel.upperBound) ? sel.lowerBound : sel.upperBound
            model.tlSel = min(dragAnchor, t)...max(dragAnchor, t)
        } else {
            dragAnchor = model.snapOutput(t, tol: 8 * L.spp, includePlayhead: true)
        }
    }

    func dragged(_ p: CGPoint, _ L: TLLayout) {
        let t = clampT(L.t(p.x))
        switch dragMode {
        case .scrub: engine.scrub(t); autoScroll(p.x, L)
        case .select:
            if abs(p.x - dragStartX) > 3 {
                let s = model.snapOutput(t, tol: 8 * L.spp, includePlayhead: true)
                model.tlSel = min(dragAnchor, s)...max(dragAnchor, s)
            }
            autoScroll(p.x, L)
        case .trim: model.updateTrim(x: p.x)
        case .scroll: scrollTo(p.x, L)
        case .capPending:
            if abs(p.x - dragStartX) > 3, let c = capPending {
                model.beginCaptionDrag(c.id, mode: c.mode, atOutput: c.t)
                dragMode = .capDrag
                model.updateCaptionDrag(toOutput: t, spp: L.spp)
            }
        case .capDrag:
            model.updateCaptionDrag(toOutput: t, spp: L.spp)
            autoScroll(p.x, L)
        case .popPending:
            if abs(p.x - dragStartX) > 3, let c = popPending {
                model.beginPopupDrag(c.id, mode: c.mode, atOutput: c.t)
                dragMode = .popDrag
                model.updatePopupDrag(toOutput: t, spp: L.spp)
            }
        case .popDrag:
            model.updatePopupDrag(toOutput: t, spp: L.spp)
            autoScroll(p.x, L)
        case .imgPending:
            if abs(p.x - dragStartX) > 3, let c = imgPending {
                model.beginImageDrag(c.id, mode: c.mode, atOutput: c.t)
                dragMode = .imgDrag
                model.updateImageDrag(toOutput: t, spp: L.spp)
            }
        case .imgDrag:
            model.updateImageDrag(toOutput: t, spp: L.spp)
            autoScroll(p.x, L)
        case .movePending:
            if abs(p.x - dragStartX) > 3, let mp = movePending {
                model.beginBlockMove(mp.segment, atOutput: mp.t)
                dragMode = .moveBlock
                model.updateBlockMove(toOutput: L.t(p.x))
            }
        case .moveBlock:
            model.updateBlockMove(toOutput: L.t(p.x))
            autoScroll(p.x, L)
        case .none: break
        }
    }

    func up(_ p: CGPoint, _ e: NSEvent, _ L: TLLayout) {
        let t = clampT(L.t(p.x))
        switch dragMode {
        case .scrub: engine.seek(t)
        case .select:
            if abs(p.x - dragStartX) <= 3 && !e.modifierFlags.contains(.shift) {
                model.tlSel = nil
                let zone = L.zone(p.y)
                if zone == .words, let w = word(at: p, L) { engine.seek(w.start) }
                else {
                    engine.seek(t)
                    if zone == .video { model.selectSegment(atOutput: t) }
                }
            } else if let s = model.tlSel, s.upperBound - s.lowerBound < 0.02 {
                model.tlSel = nil
            }
        case .trim: model.endTrim()
        case .capPending:
            // a click on a caption: select it and show it in the viewer
            if let c = capPending, let it = model.captionItem(c.id) { engine.seek(min(max(t, it.start), max(it.start, it.end - 0.01))) }
        case .capDrag: model.endCaptionDrag()
        case .popPending:
            // a click on a popup: pick it and show it in the viewer
            if let c = popPending { model.selectPopup(c.id, show: true) }
        case .popDrag: model.endPopupDrag()
        case .imgPending:
            // a click on a picture: pick it and show it in the viewer
            if let c = imgPending { model.selectImage(c.id, show: true) }
        case .imgDrag: model.endImageDrag()
        case .movePending:
            // just a click on the selected block: same as clicking any block
            model.tlSel = nil
            engine.seek(t)
            model.selectSegment(atOutput: t)
        case .moveBlock: model.endBlockMove()
        case .scroll, .none: break
        }
        capPending = nil
        popPending = nil
        imgPending = nil
        movePending = nil
        dragMode = .none
    }

    func moved(_ p: CGPoint, _ L: TLLayout) {
        hover.x = p.x
        guard model.skimming, dragMode == .none, !engine.isPlaying else { return }
        let z = L.zone(p.y)
        if z == .scroller || z == .clips { engine.endSkim(); return }
        engine.skim(clampT(L.t(p.x)))
    }

    func scrolled(_ e: NSEvent, _ p: CGPoint, _ L: TLLayout) {
        let dx = e.hasPreciseScrollingDeltas ? e.scrollingDeltaX : e.scrollingDeltaX * 8
        let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * 8
        if e.modifierFlags.contains(.option) || e.modifierFlags.contains(.command) {
            model.zoomTimeline(by: exp(Double(dy) * 0.01), around: L.t(p.x))
        } else if abs(dx) > abs(dy) {
            model.panTimeline(seconds: -Double(dx) * L.spp)
        } else if model.tlZoom > 1 {
            model.panTimeline(seconds: -Double(dy) * L.spp)
        }
    }

    func scrollTo(_ px: CGFloat, _ L: TLLayout) {
        model.tlStart = Double(px / L.width) * model.tlDuration - scrollGrab
        model.clampTimeline()
    }

    func autoScroll(_ px: CGFloat, _ L: TLLayout) {
        guard model.tlZoom > 1 else { return }
        if px < 0 { model.panTimeline(seconds: -L.vd * 0.03) }
        if px > L.width { model.panTimeline(seconds: L.vd * 0.03) }
    }

    // MARK: right-click

    func menu(_ p: CGPoint, _ L: TLLayout) -> NSMenu? {
        let m = ClosureMenu()
        let t = clampT(L.t(p.x))
        if let mk = marker(at: p, L) {
            m.add("Rename “\(mk.name)”…") { model.askRenameMarker(mk) }
            m.add("Delete Marker") { model.deleteMarker(mk.id) }
            return m
        }
        if let g = grab(at: p, L) {
            m.add("Save This Frame…") { engine.pause(); engine.seek(g.out); Task { await model.saveFrameAsking() } }
            if model.selectedClip != nil {
                m.add("Use as the Thumbnail") { engine.pause(); engine.seek(g.out); model.useFrameAsThumbnail() }
            }
            m.add("Un-grab This Frame") { model.removeGrab(master: g.master) }
            m.addSeparator()
            m.add("Save All \(model.grabsInView.count) Grabbed Frames…") { Task { await model.saveGrabsAsking() } }
            return m
        }
        switch L.zone(p.y) {
        case .popups:
            if let h = popupHit(at: p, L), let pp = model.popup(h.id) {
                model.selectPopup(pp.id)
                m.add("Edit Popup") { model.selectPopup(pp.id, show: true) }
                m.add("Start at Playhead") { model.movePopupToPlayhead(pp.id) }
                m.add("Duplicate") { model.duplicatePopup(pp.id) }
                m.add(pp.kind == .circle ? "Change to YouTube Bar" : "Change to Circle") {
                    model.updatePopup(pp.id) { $0.kind = pp.kind == .circle ? .bar : .circle }
                }
                m.add("Delete Popup") { model.removePopup(pp.id) }
                m.addSeparator()
            }
        case .images:
            if let h = imageHit(at: p, L), let o = model.image(h.id) {
                model.selectImage(o.id)
                m.add("Edit Picture") { model.selectImage(o.id, show: true) }
                m.add("Start at Playhead") { model.moveImageToPlayhead(o.id) }
                m.add("Run to the End of the Clip") { model.extendImageToEnd(o.id) }
                m.addSeparator()
                for f in ImageFit.allCases {
                    m.add(f.label, checked: o.mode == f) { model.updateImage(o.id) { $0.fit = f == .fill ? nil : f } }
                }
                m.addSeparator()
                m.add("Replace Picture…") { model.replaceImageAsking(o.id) }
                m.add("Duplicate") { model.duplicateImage(o.id) }
                m.add("Delete Picture") { model.removeImage(o.id) }
                m.addSeparator()
            }
        case .clips:
            if let c = clip(at: p, L) {
                m.add("Open “\(c.title)”") { model.select(clip: c.id) }
                m.addSeparator()
                m.add("Use", checked: c.status == .used) { model.toggleStatus(.used, for: c.id) }
                m.add("Rejected", checked: c.status == .rejected) { model.toggleStatus(.rejected, for: c.id) }
                return m
            }
        case .words where L.capsMode:
            if let it = caption(at: p, L)?.item {
                model.selectedCaption = it.id
                m.add("Edit Text") { engine.seek(it.start); model.editingCaption = it.id }
                if engine.time > it.start + 0.1 && engine.time < it.end - 0.1 {
                    m.add("Split at Playhead") { model.splitCaption(it.id, atOutput: engine.time) }
                } else {
                    m.add("Split Here") { model.splitCaption(it.id, atOutput: t) }
                }
                if model.canJoinNext(it.id) { m.add("Join with Next Caption") { model.joinCaptionWithNext(it.id) } }
                if !it.text.isEmpty { m.add("Delete Caption") { model.deleteCaption(it.id) } }
                m.addSeparator()
            }
            if model.captionsEdited {
                m.add("Reset Captions to the Transcript") { model.resetCaptions() }
                m.addSeparator()
            }
        case .words:
            if let w = word(at: p, L) {
                m.add("Fix “\(w.text)”…") { model.selection = w.index...w.index; model.beginEditingText() }
                m.add(w.hidden ? "Show “\(w.text)” in Transcript & Captions" : "Hide “\(w.text)” from Transcript & Captions") {
                    model.setHidden(w.index...w.index, !w.hidden)
                }
                m.addSeparator()
            }
        case .video:
            if model.selectedClip != nil, let pc = model.tlPieces.last(where: { $0.outStart <= t + 1e-4 }), CameraStack.isCode(pc.angle) {
                m.add("Frame the \(model.project.cameraLongName(pc.angle)) Stacked Look…") {
                    engine.seek(min(max(t, pc.outStart + 0.001), pc.outStart + pc.duration - 0.001))
                    model.showFraming = true
                }
                m.add("Stacked Looks…") { model.showStacks = true }
                m.addSeparator()
            }
            if model.selectedClip != nil, let pc = model.tlPieces.last(where: { $0.outStart <= t + 1e-4 }), !CameraStack.isCode(pc.angle) {
                let cam = p0name(pc.angle)
                m.add("Frame This \(cam) Shot on Its Own…") {
                    engine.seek(min(max(t, pc.outStart + 0.001), pc.outStart + pc.duration - 0.001))
                    model.frameScope = .shot
                    model.showFraming = true
                }
                if model.shotHasOwnFraming(pc) {
                    m.add("Use Camera \(cam)'s Framing for This Shot") { model.removeShotFraming(pc) }
                }
                if let tr = model.follow(for: pc) {
                    m.add("Pick the Followed Point Again Here…") {
                        engine.seek(min(max(t, pc.outStart + 0.001), pc.outStart + pc.duration - 0.001))
                        model.startFollowPick()
                    }
                    m.add("Stop Following in This Shot") { model.removeFollow(tr.id) }
                } else {
                    m.add("Follow a Point in This \(cam) Shot…") {
                        engine.seek(min(max(t, pc.outStart + 0.001), pc.outStart + pc.duration - 0.001))
                        model.followWholeClip = false
                        model.startFollowPick()
                    }
                }
                m.addSeparator()
            }
            if let c = model.selectedClip, let k = model.segmentIndex(atOutput: t) {
                let segs = c.segments
                let s = segs[k]
                m.add("Delete This Block") { model.selectSegment(atOutput: t); model.cutTimelineSelection() }
                m.add("Blade at Playhead") { model.bladeAtPlayhead() }
                if segs.count > 1 {
                    if k > 0 { m.add("Move Block Earlier  (⌥←)") { model.moveSegment(k, before: k - 1) } }
                    if k + 1 < segs.count { m.add("Move Block Later  (⌥→)") { model.moveSegment(k, before: k + 2) } }
                    if k > 1 { m.add("Move Block to the Start") { model.moveSegment(k, before: 0) } }
                    if k + 2 < segs.count { m.add("Move Block to the End") { model.moveSegment(k, before: segs.count) } }
                }
                // the edit point nearest the mouse
                let nearEnd = abs(L.x(s.outEnd) - p.x) < abs(L.x(s.outStart) - p.x)
                let joinIdx = nearEnd ? k : k - 1
                if joinIdx >= 0, joinIdx + 1 < segs.count {
                    if segs[joinIdx].splitAfter {
                        m.add("Join Blocks (remove the blade cut)") { model.joinSplit(atOutput: segs[joinIdx].outEnd) }
                    } else {
                        let gap = c.join(after: segs[joinIdx].rangeIndex).cut
                        if gap > 0.05 {
                            m.add(String(format: "Put Back the %.1f s Cut Here", gap)) { model.closeGap(afterRange: segs[joinIdx].rangeIndex) }
                        }
                    }
                }
                m.addSeparator()
            }
        default: break
        }
        if model.tlSel != nil {
            if model.selectedClip != nil {
                m.add("Cut Selection") { model.cutTimelineSelection() }
                // camera for just the selected stretch
                for i in model.project.videoIndices {
                    m.add("Camera \(p0name(i)) for the Selection") { model.cutTo(angle: i) }
                }
                for code in model.project.stackCodes {
                    m.add("Stacked \(model.project.cameraLongName(code)) for the Selection") { model.cutTo(angle: code) }
                }
                m.add("Automatic Camera for the Selection") { model.cutTo(angle: nil) }
                m.addSeparator()
            }
            else { m.add("Make Clip from Selection") { model.timelineSelectionToClip() } }
        }
        m.add("Add Marker at Playhead") { model.addMarker() }
        m.add(model.playheadIsGrabbed ? "Un-grab Frame at Playhead (G)" : "Grab Frame at Playhead (G)") { model.toggleGrab() }
        m.add("Save Frame at Playhead…") { Task { await model.saveFrameAsking() } }
        if model.selectedClip != nil {
            m.add("Use Frame at Playhead as Thumbnail (T)") { model.useFrameAsThumbnail() }
            m.addSeparator()
            m.add("Add Picture at Playhead…") { model.chooseImageToAdd() }
            m.add("Add Follow Popup (Circle) at Playhead") { model.addPopup(.circle) }
            m.add("Add Subscribe Bar (YouTube) at Playhead") { model.addPopup(.bar) }
        }
        m.addSeparator()
        m.add("Zoom to Fit") { model.fitTimeline() }
        return m
    }

    func p0name(_ i: Int) -> String { model.project.cameraName(i) }

    // MARK: filmstrip

    struct Tile { var rect: CGRect; var clip: CGRect; var image: CGImage?; var color: Color }

    func filmstrip(_ L: TLLayout) -> [Tile] {
        let _ = thumbs.version
        let clip = model.selectedClip
        let segs = model.tlSegments
        let pieces = model.tlPieces
        let h = L.videoH - 8
        var out: [Tile] = []
        for pc in pieces {
            let a = max(L.start, pc.outStart), b = min(L.start + L.vd, pc.outStart + pc.duration)
            if let st = model.project.stack(code: pc.angle), b > a {
                // a stacked look: the top camera's pictures above the bottom camera's, each half the height
                out += stackTiles(L, pc: pc, stack: st, a: a, b: b, clip: clip, segs: segs, h: h)
                if out.count > 400 { break }
                continue
            }
            guard b > a, pc.angle < model.project.angles.count else { continue }
            let src = pc.angle < model.sources.count ? model.sources[pc.angle] : nil
            let aspect = src.map { $0.naturalSize.width / max(1, $0.naturalSize.height) } ?? 16 / 9
            let tileW = max(24, h * aspect)
            let step = ThumbCache.step(for: Double(tileW) * L.spp)
            let x0 = L.x(0)
            let xa = L.x(a), xb = L.x(b)
            var k = Int(floor((xa - x0) / tileW))
            let color = angleColors[pc.angle % angleColors.count]
            while x0 + CGFloat(k) * tileW < xb {
                let tx = x0 + CGFloat(k) * tileW
                // a hair inside the piece: at its very edge the time belongs to the block before (another moment, once blocks are moved)
                let tc = min(b - 1e-4, max(a + 1e-4, L.t(tx + tileW / 2)))
                let master = clip?.masterTime(forOutput: tc) ?? tc
                let img = thumbs.image(angle: pc.angle, sourceTime: master + model.project.angles[pc.angle].offset,
                                       step: step, loaded: src)
                // clip to the block this piece is in
                var cr = CGRect(x: xa, y: L.videoY + 5, width: xb - xa, height: h)
                if let s = segs.first(where: { tc >= $0.outStart - 1e-6 && tc <= $0.outEnd + 1e-6 }) {
                    cr = cr.intersection(CGRect(x: L.x(s.outStart) + 1, y: cr.minY, width: L.x(s.outEnd) - L.x(s.outStart) - 2, height: h))
                }
                out.append(Tile(rect: CGRect(x: tx, y: L.videoY + 5, width: tileW, height: h), clip: cr, image: img, color: color))
                k += 1
                if out.count > 400 { break }
            }
        }
        return out
    }

    func stackTiles(_ L: TLLayout, pc: EditPiece, stack st: CameraStack, a: Double, b: Double, clip: Clip?, segs: [ClipSegment], h: CGFloat) -> [Tile] {
        var out: [Tile] = []
        let hh = (h / 2).rounded(.down)
        for (row, cam) in [st.top, st.bottom].enumerated() {
            let src = cam < model.sources.count ? model.sources[cam] : nil
            let aspect = src.map { $0.naturalSize.width / max(1, $0.naturalSize.height) } ?? 16 / 9
            let tileW = max(16, hh * aspect)
            let step = ThumbCache.step(for: Double(tileW) * L.spp)
            let x0 = L.x(0), xa = L.x(a), xb = L.x(b)
            let y = L.videoY + 5 + CGFloat(row) * (h - hh)
            var k = Int(floor((xa - x0) / tileW))
            let color = angleColors[cam % angleColors.count]
            while x0 + CGFloat(k) * tileW < xb {
                let tx = x0 + CGFloat(k) * tileW
                let tc = min(b - 1e-4, max(a + 1e-4, L.t(tx + tileW / 2)))
                let master = clip?.masterTime(forOutput: tc) ?? tc
                let img = thumbs.image(angle: cam, sourceTime: master + model.project.angles[cam].offset, step: step, loaded: src)
                var cr = CGRect(x: xa, y: y, width: xb - xa, height: hh)
                if let s = segs.first(where: { tc >= $0.outStart - 1e-6 && tc <= $0.outEnd + 1e-6 }) {
                    cr = cr.intersection(CGRect(x: L.x(s.outStart) + 1, y: cr.minY, width: L.x(s.outEnd) - L.x(s.outStart) - 2, height: hh))
                }
                out.append(Tile(rect: CGRect(x: tx, y: y, width: tileW, height: hh), clip: cr, image: img, color: color))
                k += 1
                if out.count > 300 { break }
            }
        }
        return out
    }

    // MARK: drawing

    func draw(_ ctx: GraphicsContext, _ L: TLLayout, tiles: [Tile], lanes: [WaveLane], columns: Int) {
        let W = L.width
        let end = L.start + L.vd
        let p = model.project
        let clip = model.selectedClip

        // lane backgrounds
        ctx.fill(Path(CGRect(x: 0, y: 0, width: W, height: TLLayout.rulerH)), with: .color(Color.primary.opacity(0.05)))
        ctx.fill(Path(CGRect(x: 0, y: L.videoY, width: W, height: L.videoH)), with: .color(Color.black.opacity(0.18)))
        ctx.fill(Path(CGRect(x: 0, y: L.audioY, width: W, height: L.audioH)), with: .color(Color.primary.opacity(0.04)))

        // ruler
        let ticks = [1.0 / 30, 0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1200]
        let step = ticks.first { CGFloat($0 / L.vd) * W >= 70 } ?? 1200
        var t = (L.start / step).rounded(.down) * step
        while t <= end {
            let px = L.x(t)
            ctx.fill(Path(CGRect(x: px, y: TLLayout.rulerH - 7, width: 1, height: 7)), with: .color(.secondary.opacity(0.8)))
            let label = step < 1 ? String(format: "%@.%02d", fmtTime(t), Int((t - floor(t)) * 100 + 0.5) % 100) : fmtTime(t)
            ctx.draw(Text(label).font(.system(size: 9.5).monospacedDigit()).foregroundColor(.secondary), at: CGPoint(x: px + 3, y: 2), anchor: .topLeading)
            for k in 1..<5 {
                let mt = t + step * Double(k) / 5
                if mt < end { ctx.fill(Path(CGRect(x: L.x(mt), y: TLLayout.rulerH - 3, width: 1, height: 3)), with: .color(.secondary.opacity(0.4))) }
            }
            t += step
        }

        // clips on the full recording
        if L.hasClipsLane {
            let rows = clipRows().row
            for c in p.clips where c.end > L.start && c.start < end {
                let xa = max(-2, L.x(c.start)), xb = min(W + 2, L.x(c.end))
                let r = CGRect(x: xa, y: L.clipsY + 2 + CGFloat(rows[c.id] ?? 0) * TLLayout.clipRowH, width: max(2, xb - xa), height: TLLayout.clipRowH - 2)
                let col: Color = c.status == .used ? Brand.gold : c.status == .rejected ? .red : .purple
                ctx.fill(Path(roundedRect: r, cornerRadius: 3), with: .color(col.opacity(c.status == .rejected ? 0.3 : 0.55)))
                ctx.stroke(Path(roundedRect: r, cornerRadius: 3), with: .color(col.opacity(0.9)), lineWidth: 1)
                if r.width > 30 {
                    var lctx = ctx; lctx.clip(to: Path(r.insetBy(dx: 3, dy: 0)))
                    let mark = c.status == .used ? "✓ " : c.status == .rejected ? "✕ " : ""
                    lctx.draw(Text(mark + c.title).font(.system(size: 9.5, weight: .semibold)).foregroundColor(.primary),
                              at: CGPoint(x: r.minX + 4, y: r.midY), anchor: .leading)
                }
            }
        }

        // picture track: blocks with filmstrip
        let segs = model.tlSegments
        for s in segs where s.outEnd > L.start && s.outStart < end {
            let r = CGRect(x: L.x(s.outStart) + 1, y: L.videoY + 2, width: max(2, L.x(s.outEnd) - L.x(s.outStart) - 2), height: L.videoH - 4)
            ctx.fill(Path(roundedRect: r, cornerRadius: 5), with: .color(Color(white: 0.16)))
        }
        for tile in tiles {
            var tctx = ctx
            tctx.clip(to: Path(tile.clip))
            if let img = tile.image {
                tctx.draw(Image(decorative: img, scale: 1), in: tile.rect)
            } else {
                tctx.fill(Path(tile.rect.insetBy(dx: 0.5, dy: 0)), with: .color(tile.color.opacity(0.25)))
            }
            tctx.fill(Path(CGRect(x: tile.rect.maxX - 0.5, y: tile.rect.minY, width: 0.5, height: tile.rect.height)), with: .color(.black.opacity(0.35)))
        }
        // camera colour band + names
        for pc in model.tlPieces {
            let a = max(L.start, pc.outStart), b = min(end, pc.outStart + pc.duration)
            guard b > a else { continue }
            let xa = L.x(a), xb = L.x(b)
            let cols = cameraColors(p, pc.angle)
            let col = cols.first ?? angleColors[pc.angle % angleColors.count]
            if cols.count == 2 {
                // stacked look: top camera's colour over the bottom camera's
                ctx.fill(Path(CGRect(x: xa, y: L.videoY + 2, width: max(1, xb - xa), height: 2)), with: .color(cols[0]))
                ctx.fill(Path(CGRect(x: xa, y: L.videoY + 4, width: max(1, xb - xa), height: 2)), with: .color(cols[1]))
                if xb - xa > 34 {
                    let name = p.cameraName(pc.angle)
                    let lr = CGRect(x: xa + 3, y: L.videoY + 8, width: CGFloat(name.count) * 7 + 20, height: 14)
                    ctx.fill(Path(roundedRect: lr, cornerRadius: 3), with: .color(.black.opacity(0.55)))
                    ctx.draw(Text(Image(systemName: "rectangle.split.1x2")).font(.system(size: 9, weight: .bold)).foregroundColor(cols[0]),
                             at: CGPoint(x: lr.minX + 4, y: lr.midY), anchor: .leading)
                    ctx.draw(Text(name).font(.system(size: 9.5, weight: .bold)).foregroundColor(.white),
                             at: CGPoint(x: lr.minX + 16, y: lr.midY), anchor: .leading)
                }
                if pc.outStart > L.start { ctx.fill(Path(CGRect(x: L.x(pc.outStart) - 0.5, y: L.videoY + 2, width: 1, height: L.videoH - 4)), with: .color(col.opacity(0.9))) }
                continue
            }
            ctx.fill(Path(CGRect(x: xa, y: L.videoY + 2, width: max(1, xb - xa), height: 4)), with: .color(col))
            if pc.outStart > L.start { ctx.fill(Path(CGRect(x: L.x(pc.outStart) - 0.5, y: L.videoY + 2, width: 1, height: L.videoH - 4)), with: .color(col.opacity(0.9))) }
            if xb - xa > 26, pc.angle < p.angles.count {
                let name = p.angles[pc.angle].shortName
                let own = clip != nil && model.shotHasOwnFraming(pc)
                let lr = CGRect(x: xa + 3, y: L.videoY + 8, width: CGFloat(name.count) * 7 + 8 + (own ? 14 : 0), height: 14)
                ctx.fill(Path(roundedRect: lr, cornerRadius: 3), with: .color(.black.opacity(0.55)))
                ctx.draw(Text(name).font(.system(size: 9.5, weight: .bold)).foregroundColor(col),
                         at: CGPoint(x: lr.minX + 4, y: lr.midY), anchor: .leading)
                if own {
                    // this shot is framed on its own
                    ctx.draw(Text(Image(systemName: "crop")).font(.system(size: 9, weight: .bold)).foregroundColor(Brand.gold),
                             at: CGPoint(x: lr.maxX - 4, y: lr.midY), anchor: .trailing)
                }
            }
        }
        // shots that follow a point: a teal line along the bottom; orange where it wasn't seen, red where it runs off the picture
        if clip != nil {
            for pc in model.tlPieces where model.follow(for: pc) != nil {
                let a = max(L.start, pc.outStart), b = min(end, pc.outStart + pc.duration)
                guard b > a else { continue }
                let y = L.videoY + L.videoH - 8
                ctx.fill(Path(roundedRect: CGRect(x: L.x(a) + 3, y: y, width: max(2, L.x(b) - L.x(a) - 6), height: 3), cornerRadius: 1.5),
                         with: .color(followColor))
                if let path = model.followPath(for: pc) {
                    for (spans, col) in [(path.held, Color.orange), (path.edges, Color.red)] {
                        for h in spans {
                            let oa = max(a, pc.outStart + (h.lowerBound - pc.masterStart)), ob = min(b, pc.outStart + (h.upperBound - pc.masterStart))
                            guard ob > oa else { continue }
                            ctx.fill(Path(CGRect(x: L.x(oa), y: y - 1, width: max(2, L.x(ob) - L.x(oa)), height: 5)), with: .color(col))
                        }
                    }
                }
            }
        }
        // block outlines, edit points
        for (k, s) in segs.enumerated() where s.outEnd > L.start && s.outStart < end {
            let r = CGRect(x: L.x(s.outStart) + 1, y: L.videoY + 2, width: max(2, L.x(s.outEnd) - L.x(s.outStart) - 2), height: L.videoH - 4)
            ctx.stroke(Path(roundedRect: r, cornerRadius: 5), with: .color(.white.opacity(0.35)), lineWidth: 1)
            if let c = clip, k + 1 < segs.count, !s.splitAfter {
                let j = c.join(after: s.rangeIndex)
                let ex = L.x(s.outEnd)
                if j.moved {
                    // the next block was moved here (it plays out of recording order): a gold diamond
                    var dia = Path()
                    dia.move(to: CGPoint(x: ex, y: L.videoY - 2)); dia.addLine(to: CGPoint(x: ex + 4, y: L.videoY + 2))
                    dia.addLine(to: CGPoint(x: ex, y: L.videoY + 6)); dia.addLine(to: CGPoint(x: ex - 4, y: L.videoY + 2)); dia.closeSubpath()
                    ctx.fill(dia, with: .color(Brand.gold))
                } else if j.cut > 0.001 {
                    // something was cut out here
                    var tri = Path()
                    tri.move(to: CGPoint(x: ex - 5, y: L.videoY - 1)); tri.addLine(to: CGPoint(x: ex + 5, y: L.videoY - 1)); tri.addLine(to: CGPoint(x: ex, y: L.videoY + 5))
                    ctx.fill(tri, with: .color(.red))
                }
            }
        }
        if model.tlSegmentSelected, let sel = model.tlSel,
           let s = segs.first(where: { abs($0.outStart - sel.lowerBound) < 0.001 && abs($0.outEnd - sel.upperBound) < 0.001 }) {
            let r = CGRect(x: L.x(s.outStart) + 1, y: L.videoY + 2, width: max(2, L.x(s.outEnd) - L.x(s.outStart) - 2), height: L.videoH - 4)
            ctx.stroke(Path(roundedRect: r, cornerRadius: 5), with: .color(.yellow), lineWidth: 3)
        }
        // a block being dragged to a new place: its old spot dimmed, the block under the mouse, a line where it would land
        if let d = model.blockMove, segs.indices.contains(d.segment) {
            let s = segs[d.segment]
            let r0 = CGRect(x: L.x(s.outStart) + 1, y: L.videoY + 2, width: max(2, L.x(s.outEnd) - L.x(s.outStart) - 2), height: L.videoH - 4)
            ctx.fill(Path(roundedRect: r0, cornerRadius: 5), with: .color(.black.opacity(0.55)))
            let gx = L.x(d.at - d.grab)
            let gr = CGRect(x: gx + 1, y: L.videoY + 6, width: r0.width, height: L.videoH - 12)
            ctx.fill(Path(roundedRect: gr, cornerRadius: 5), with: .color(Brand.gold.opacity(0.28)))
            ctx.stroke(Path(roundedRect: gr, cornerRadius: 5), with: .color(.yellow), lineWidth: 2)
            if gr.width > 60 {
                ctx.draw(Text(fmtSpan(s.master.duration)).font(.system(size: 10, weight: .bold).monospacedDigit()).foregroundColor(.yellow),
                         at: CGPoint(x: gr.midX, y: gr.midY), anchor: .center)
            }
            if d.to != d.segment && d.to != d.segment + 1 {
                let lx = d.to < segs.count ? L.x(segs[d.to].outStart) : L.x(segs.last?.outEnd ?? 0)
                ctx.fill(Path(CGRect(x: lx - 1.5, y: L.videoY - 3, width: 3, height: L.videoH + 6)), with: .color(.yellow))
            }
        }
        // manual camera cuts
        if let c = clip {
            for sw in c.switches {
                if let o = c.outputTime(forMaster: sw.time), o >= L.start, o <= end {
                    let px = L.x(o)
                    var tri = Path()
                    tri.move(to: CGPoint(x: px - 4, y: L.videoY + 6)); tri.addLine(to: CGPoint(x: px + 4, y: L.videoY + 6)); tri.addLine(to: CGPoint(x: px, y: L.videoY + 12))
                    ctx.fill(tri, with: .color(.white))
                }
            }
        }
        // the edge being trimmed
        if let d = model.trimDrag {
            let bx = d.startX + CGFloat((d.current - d.edgeMaster) / d.spp)
            let y0 = L.videoY, h = L.videoH
            var br = Path()
            let dir: CGFloat = d.edge.side == .start ? 1 : -1
            br.move(to: CGPoint(x: bx + 6 * dir, y: y0 + 1)); br.addLine(to: CGPoint(x: bx, y: y0 + 1))
            br.addLine(to: CGPoint(x: bx, y: y0 + h - 1)); br.addLine(to: CGPoint(x: bx + 6 * dir, y: y0 + h - 1))
            ctx.stroke(br, with: .color(.yellow), lineWidth: 3)
            // the frame at the new edge
            let ang0 = Schedule.angle(at: d.current, clip: d.original, auto: model.auto, project: p)
            let ang = p.cameras(of: ang0).first ?? ang0
            let src = ang < model.sources.count ? model.sources[ang] : nil
            let ph = h - 10, pw = ph * 16 / 9
            let px = d.edge.side == .start ? bx + 8 : bx - 8 - pw
            let pr = CGRect(x: min(max(2, px), W - pw - 2), y: y0 + 5, width: pw, height: ph)
            if let img = thumbs.image(angle: ang, sourceTime: d.current + (ang < p.angles.count ? p.angles[ang].offset : 0), step: 0.25, loaded: src) {
                ctx.draw(Image(decorative: img, scale: 1), in: pr)
            }
            ctx.stroke(Path(pr), with: .color(.yellow), lineWidth: 1)
            let delta = (d.current - d.edgeMaster) * (d.edge.side == .end ? 1 : -1)
            let label = String(format: "%@%.2f s", delta >= 0 ? "+" : "−", abs(delta))
            ctx.draw(Text(label).font(.system(size: 11, weight: .bold).monospacedDigit()).foregroundColor(.yellow),
                     at: CGPoint(x: pr.midX, y: pr.maxY - 2), anchor: .bottom)
        }

        if L.popupsLane { drawPopups(ctx, L) }
        if L.imagesLane { drawImages(ctx, L) }
        if L.capsMode { drawCaptions(ctx, L) } else {
        // words
        let ws = model.tlWords()
        var lo = 0, hi = ws.count - 1
        while lo <= hi { let mid = (lo + hi) / 2; if ws[mid].end < L.start { lo = mid + 1 } else { hi = mid - 1 } }
        var k = lo
        let cur = model.currentWord
        let editing = model.editingWords
        var drawnText = 0
        while k < ws.count && ws[k].start <= end {
            let w = ws[k]
            let xa = L.x(w.start), xb = L.x(w.end)
            let r = CGRect(x: xa + 0.5, y: L.wordsY + 2, width: max(1, xb - xa - 1), height: TLLayout.wordsH - 4)
            let spk = speakerColors[(w.index < p.words.count ? p.words[w.index].speaker : 0) % speakerColors.count]
            let isCur = w.index == cur
            let isEdit = editing?.contains(w.index) ?? false
            if w.hidden && !isEdit && !isCur {
                // hidden from the transcript / captions: just a dashed outline (the sound is still there)
                ctx.stroke(Path(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 3), with: .color(.secondary.opacity(0.6)),
                           style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
            } else {
                ctx.fill(Path(roundedRect: r, cornerRadius: 3), with: .color(isEdit ? .yellow.opacity(0.7) : isCur ? Color(nsColor: spk).opacity(0.55) : Color(nsColor: spk).opacity(0.22)))
            }
            if r.width > CGFloat(min(w.text.count, 4)) * 5 + 6 && drawnText < 250 {
                var wctx = ctx; wctx.clip(to: Path(r.insetBy(dx: 2, dy: 0)))
                wctx.draw(Text(w.text).font(.system(size: 10)).foregroundColor(w.hidden ? .secondary : .primary).strikethrough(w.hidden), at: CGPoint(x: r.minX + 3, y: r.midY), anchor: .leading)
                drawnText += 1
            }
            k += 1
        }
        }

        // sound
        let laneH = L.audioH / CGFloat(max(1, lanes.count))
        let colW = W / CGFloat(columns)
        for (li, lane) in lanes.enumerated() {
            let y0 = L.audioY + laneH * CGFloat(li)
            let mid = y0 + laneH / 2, amp = laneH * 0.46
            if li > 0 { ctx.fill(Path(CGRect(x: 0, y: y0, width: W, height: 1)), with: .color(.primary.opacity(0.08))) }
            for c in 0..<min(columns, lane.values.count) {
                let h = max(0.5, CGFloat(lane.values[c]) * amp)
                let color = lane.color.count == 1 ? lane.color[0] : lane.color[c]
                ctx.fill(Path(CGRect(x: CGFloat(c) * colW, y: mid - h, width: max(1, colW - 0.5), height: 2 * h)),
                         with: .color(color.opacity(lane.heard[c] ? 0.9 : 0.25)))
            }
            if !lane.name.isEmpty {
                ctx.draw(Text(lane.name).font(.system(size: 9, weight: .bold)).foregroundColor(.primary.opacity(0.8)),
                         at: CGPoint(x: 4, y: y0 + 2), anchor: .topLeading)
            }
        }
        if !each {
            let segsS: [(Double, Double, [Bool])] = {
                if let c = clip {
                    return c.soundOutputSegments().map { ($0.start, $0.end, $0.on) }
                }
                return [(0, model.tlDuration, model.fullMix.on)]
            }()
            for (a, b, on) in segsS where b > L.start && a < end {
                let xa = L.x(max(a, L.start)), w = L.x(min(b, end)) - xa
                if a > L.start { ctx.fill(Path(CGRect(x: L.x(a) - 0.5, y: L.audioY, width: 1, height: L.audioH)), with: .color(.primary.opacity(0.5))) }
                let label = soundLabel(p, on)
                if w > CGFloat(label.count) * 6 + 8 {
                    ctx.draw(Text(label).font(.system(size: 9, weight: .bold)).foregroundColor(.primary.opacity(0.85)),
                             at: CGPoint(x: xa + 4, y: L.audioY + 2), anchor: .topLeading)
                }
            }
        }
        // cut points through the sound too
        if clip != nil {
            for (i, s) in segs.enumerated() where i + 1 < segs.count && !s.splitAfter && s.outEnd >= L.start && s.outEnd <= end {
                let moved = clip?.join(after: s.rangeIndex).moved ?? false
                ctx.fill(Path(CGRect(x: L.x(s.outEnd) - 0.5, y: L.wordsY, width: 1, height: L.audioY + L.audioH - L.wordsY)),
                         with: .color(moved ? Brand.gold.opacity(0.8) : .red.opacity(0.6)))
            }
        }

        // markers
        for (mk, o) in model.markersOnTimeline() where o >= L.start - L.spp * 10 && o <= end {
            let px = L.x(o)
            var flag = Path()
            flag.move(to: CGPoint(x: px - 5, y: 4)); flag.addLine(to: CGPoint(x: px + 5, y: 4))
            flag.addLine(to: CGPoint(x: px + 5, y: 12)); flag.addLine(to: CGPoint(x: px, y: 17)); flag.addLine(to: CGPoint(x: px - 5, y: 12))
            flag.closeSubpath()
            ctx.fill(flag, with: .color(.orange))
            ctx.fill(Path(CGRect(x: px - 0.5, y: L.videoY, width: 1, height: L.videoH)), with: .color(.orange.opacity(0.8)))
            if !mk.name.isEmpty {
                ctx.draw(Text(mk.name).font(.system(size: 9, weight: .semibold)).foregroundColor(.orange),
                         at: CGPoint(x: px + 7, y: 11), anchor: .leading)
            }
        }

        // grabbed frames (G): a gold camera on the ruler; the clip's thumbnail frame: a green picture
        let grabIcon = { () -> GraphicsContext.ResolvedImage in var r = ctx.resolve(Image(systemName: "camera.fill")); r.shading = .color(Brand.gold); return r }()
        for g in model.grabsInView where g.out >= L.start - L.spp * 10 && g.out <= end {
            let px = L.x(g.out)
            ctx.draw(grabIcon, in: CGRect(x: px - 6, y: TLLayout.rulerH - 11, width: 12, height: 9))
            ctx.fill(Path(CGRect(x: px - 0.5, y: L.videoY, width: 1, height: L.videoH)), with: .color(Brand.gold.opacity(0.85)))
        }
        if let c = clip, c.thumbnail?.time != nil, c.thumbnail?.source == .clip {
            let o = model.thumbnailOutTime(c)
            if o >= L.start - L.spp * 10 && o <= end {
                let px = L.x(o)
                var r = ctx.resolve(Image(systemName: "photo.fill")); r.shading = .color(Brand.green)
                ctx.draw(r, in: CGRect(x: px - 6, y: TLLayout.rulerH - 11, width: 12, height: 9))
                ctx.fill(Path(CGRect(x: px - 0.5, y: L.videoY, width: 1, height: L.videoH)), with: .color(Brand.green.opacity(0.85)))
            }
        }

        // range selection
        if !model.tlSegmentSelected, let sel = model.tlSel, sel.upperBound > L.start, sel.lowerBound < end {
            let xa = L.x(max(sel.lowerBound, L.start)), xb = L.x(min(sel.upperBound, end))
            let r = CGRect(x: xa, y: TLLayout.rulerH, width: max(1, xb - xa), height: L.audioY + L.audioH - TLLayout.rulerH)
            ctx.fill(Path(r), with: .color(Brand.green.opacity(0.18)))
            ctx.stroke(Path(r), with: .color(Color.yellow.opacity(0.9)), lineWidth: 1.5)
            // range handles on the ruler
            ctx.fill(Path(CGRect(x: xa, y: TLLayout.rulerH - 4, width: max(1, xb - xa), height: 4)), with: .color(.yellow.opacity(0.8)))
        }

        // overview / scroller
        let d = model.tlDuration
        ctx.fill(Path(roundedRect: CGRect(x: 0, y: L.scrollY + 2, width: W, height: TLLayout.scrollH - 4), cornerRadius: 4), with: .color(.primary.opacity(0.08)))
        for s in segs {
            ctx.fill(Path(CGRect(x: CGFloat(s.outStart / d) * W, y: L.scrollY + 4, width: max(1, CGFloat(s.master.duration / d) * W - 1), height: TLLayout.scrollH - 8)),
                     with: .color(.primary.opacity(0.12)))
        }
        let ta = CGFloat(L.start / d) * W, tb = CGFloat((L.start + L.vd) / d) * W
        ctx.fill(Path(roundedRect: CGRect(x: ta, y: L.scrollY + 2, width: max(8, tb - ta), height: TLLayout.scrollH - 4), cornerRadius: 4),
                 with: .color(.primary.opacity(model.tlZoom > 1.001 ? 0.35 : 0.15)))
    }
}

extension TimelinePanel {
    /// The popups lane: one block per follow popup, in its brand's colour, with a tick where the button gets tapped.
    func drawPopups(_ ctx: GraphicsContext, _ L: TLLayout) {
        let end = L.start + L.vd
        ctx.fill(Path(CGRect(x: 0, y: L.popupsY, width: L.width, height: TLLayout.popupsH)), with: .color(Brand.gold.opacity(0.06)))
        for pp in model.clipPopups {
            let sp = model.popupSpan(pp)
            guard sp.end > L.start && sp.start < end else { continue }
            let xa = L.x(sp.start), xb = L.x(sp.end)
            let r = CGRect(x: xa + 0.5, y: L.popupsY + 1, width: max(3, xb - xa - 1), height: TLLayout.popupsH - 2)
            let b = Popups.brand(for: pp, project: model.project)
            let col = b.color.color
            let sel = pp.id == model.selectedPopup
            ctx.fill(Path(roundedRect: r, cornerRadius: 5), with: .color(col.opacity(sel ? 0.85 : 0.6)))
            ctx.stroke(Path(roundedRect: r, cornerRadius: 5), with: .color(col), lineWidth: 1)
            if let tp = Popups.tapTime(pp, start: sp.start, end: sp.end) {
                for tt in [tp] + (pp.kind == .bar ? [tp + Popups.bellDelay] : []) {
                    let x = L.x(tt)
                    if x > r.minX + 2 && x < r.maxX - 2 {
                        ctx.fill(Path(CGRect(x: x - 0.5, y: r.maxY - 5, width: 1.5, height: 4)), with: .color(.white.opacity(0.85)))
                    }
                }
            }
            if sel { ctx.stroke(Path(roundedRect: r.insetBy(dx: -0.5, dy: -0.5), cornerRadius: 5), with: .color(.yellow), lineWidth: 2) }
            if r.width > 16 {
                var tctx = ctx; tctx.clip(to: Path(r.insetBy(dx: 4, dy: 0)))
                let w = Popups.words(pp, b).before
                let label = Text(Image(systemName: pp.kind.icon)) + Text(" " + w + " · " + b.name)
                tctx.draw(label.font(.system(size: 10, weight: .semibold)).foregroundColor(.white),
                          at: CGPoint(x: r.minX + 5, y: r.midY), anchor: .leading)
            }
        }
    }

    /// The pictures lane: one block per picture laid over the clip, with a small copy of it at the start.
    func drawImages(_ ctx: GraphicsContext, _ L: TLLayout) {
        let end = L.start + L.vd
        let col = Brand.green
        ctx.fill(Path(CGRect(x: 0, y: L.imagesY, width: L.width, height: TLLayout.imagesH)), with: .color(col.opacity(0.06)))
        for o in model.clipImages {
            let sp = model.imageSpan(o)
            guard sp.end > L.start && sp.start < end else { continue }
            let xa = L.x(sp.start), xb = L.x(sp.end)
            let r = CGRect(x: xa + 0.5, y: L.imagesY + 1, width: max(3, xb - xa - 1), height: TLLayout.imagesH - 2)
            let sel = o.id == model.selectedImage
            ctx.fill(Path(roundedRect: r, cornerRadius: 4), with: .color(col.opacity(sel ? 0.8 : 0.5)))
            ctx.stroke(Path(roundedRect: r, cornerRadius: 4), with: .color(col), lineWidth: 1)
            // fades: a light wedge at each end
            let f = CGFloat(min(o.fadeTime, (sp.end - sp.start) / 2) / L.vd) * L.width
            if f > 2 {
                var a = Path(); a.move(to: CGPoint(x: r.minX, y: r.maxY)); a.addLine(to: CGPoint(x: r.minX + f, y: r.minY)); a.addLine(to: CGPoint(x: r.minX, y: r.minY)); a.closeSubpath()
                var b = Path(); b.move(to: CGPoint(x: r.maxX, y: r.maxY)); b.addLine(to: CGPoint(x: r.maxX - f, y: r.minY)); b.addLine(to: CGPoint(x: r.maxX, y: r.minY)); b.closeSubpath()
                ctx.fill(a, with: .color(.black.opacity(0.25))); ctx.fill(b, with: .color(.black.opacity(0.25)))
            }
            var tctx = ctx; tctx.clip(to: Path(roundedRect: r.insetBy(dx: 1, dy: 1), cornerRadius: 3))
            var tx = r.minX + 5
            if r.width > 30, let th = ImageOverlays.thumb(o.path) {
                let h = r.height - 4, w = min(h * CGFloat(th.width) / CGFloat(max(1, th.height)), h * 2)
                tctx.draw(Image(decorative: th, scale: 1), in: CGRect(x: max(r.minX, L.x(max(sp.start, L.start))) + 3, y: r.minY + 2, width: w, height: h))
                tx = max(r.minX, L.x(max(sp.start, L.start))) + w + 7
            }
            if r.maxX - tx > 20 {
                let label = Text(Image(systemName: o.mode.icon)) + Text(" " + o.label)
                tctx.draw(label.font(.system(size: 10, weight: .semibold)).foregroundColor(.white), at: CGPoint(x: tx, y: r.midY), anchor: .leading)
            }
            if sel { ctx.stroke(Path(roundedRect: r.insetBy(dx: -0.5, dy: -0.5), cornerRadius: 4), with: .color(.yellow), lineWidth: 2) }
        }
    }

    /// The captions lane: one block per caption, like Final Cut's caption lane.
    func drawCaptions(_ ctx: GraphicsContext, _ L: TLLayout) {
        let end = L.start + L.vd
        let on = model.selectedClip?.captions ?? true
        let r0 = CGRect(x: 0, y: L.wordsY, width: L.width, height: L.wordsLaneH)
        ctx.fill(Path(r0), with: .color(Color.purple.opacity(0.05)))
        var drawn = 0
        for it in model.captionItems where it.end > L.start && it.start < end {
            let xa = L.x(it.start), xb = L.x(it.end)
            let r = CGRect(x: xa + 0.5, y: L.wordsY + 2, width: max(2, xb - xa - 1), height: L.wordsLaneH - 4)
            let sel = it.id == model.selectedCaption
            let col = Color(red: 0.62, green: 0.38, blue: 0.95)
            if it.text.isEmpty {
                ctx.stroke(Path(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 4), with: .color(.secondary.opacity(0.7)),
                           style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            } else {
                ctx.fill(Path(roundedRect: r, cornerRadius: 4), with: .color(col.opacity(on ? (sel ? 0.8 : 0.5) : 0.2)))
                ctx.stroke(Path(roundedRect: r, cornerRadius: 4), with: .color(col.opacity(on ? 1 : 0.4)), lineWidth: 1)
            }
            if sel { ctx.stroke(Path(roundedRect: r.insetBy(dx: -0.5, dy: -0.5), cornerRadius: 4), with: .color(.yellow), lineWidth: 2) }
            if r.width > 14 && drawn < 200 {
                var tctx = ctx; tctx.clip(to: Path(r.insetBy(dx: 4, dy: 0)))
                let label = it.text.isEmpty ? "no caption" : it.text
                tctx.draw(Text(label).font(.system(size: 10.5, weight: it.text.isEmpty ? .regular : .semibold))
                            .foregroundColor(it.text.isEmpty ? .secondary : (on ? .white : .secondary)).italic(it.text.isEmpty),
                          at: CGPoint(x: r.minX + 5, y: r.midY), anchor: .leading)
                drawn += 1
            }
            if it.isHand && r.width > 30 {
                // a small mark on captions edited by hand
                ctx.fill(Path(ellipseIn: CGRect(x: r.maxX - 7, y: r.minY + 3, width: 4, height: 4)), with: .color(.white.opacity(0.8)))
            }
        }
        if !on {
            ctx.draw(Text("Captions are off for this clip").font(.system(size: 9.5, weight: .semibold)).foregroundColor(.secondary),
                     at: CGPoint(x: L.width - 6, y: L.wordsY + L.wordsLaneH / 2), anchor: .trailing)
        }
    }
}

// MARK: - Playhead & skimmer (redrawn on their own, so playback doesn't redraw the filmstrip)

struct PlayheadOverlay: View {
    @ObservedObject var model: ProjectModel
    @ObservedObject var engine: PlayerEngine
    @ObservedObject var hover: TLHover
    var L: TLLayout

    var body: some View {
        Canvas { ctx, size in
            if let hx = hover.x, model.trimDrag == nil, hx >= 0, hx <= L.width {
                ctx.fill(Path(CGRect(x: hx - 0.5, y: 0, width: 1, height: L.scrollY)), with: .color(model.skimming ? .pink.opacity(0.9) : .primary.opacity(0.25)))
                if model.skimming {
                    let t = L.t(hx)
                    ctx.draw(Text(fmtTime(t, frac: true)).font(.system(size: 9, weight: .semibold).monospacedDigit()).foregroundColor(.pink),
                             at: CGPoint(x: min(hx + 4, L.width - 40), y: TLLayout.rulerH + 1), anchor: .topLeading)
                }
            }
            let t = engine.time
            guard t >= L.start - 0.001, t <= L.start + L.vd + 0.001 else { return }
            let px = L.x(t)
            ctx.fill(Path(CGRect(x: px - 1, y: 0, width: 2, height: L.scrollY)), with: .color(.red))
            var head = Path()
            head.move(to: CGPoint(x: px - 6, y: 0)); head.addLine(to: CGPoint(x: px + 6, y: 0)); head.addLine(to: CGPoint(x: px, y: 8))
            ctx.fill(head, with: .color(.red))
        }
        .onChange(of: engine.time) { _, t in
            // keep the playhead in view while playing
            if engine.isPlaying && model.tlZoom > 1 && (t < L.start || t > L.start + L.vd * 0.97) {
                model.tlStart = t - L.vd * 0.05
                model.clampTimeline()
            }
        }
    }
}

// MARK: - Toolbar

struct TimelineToolbar: View {
    @ObservedObject var model: ProjectModel
    @ObservedObject var engine: PlayerEngine
    @AppStorage("waveEachSource") var each = false

    var body: some View {
        HStack(spacing: 10) {
            Text("\(fmtTime(engine.time, frac: true))")
                .font(.system(size: 15, weight: .semibold).monospacedDigit())
                .frame(minWidth: 64, alignment: .leading)
            Text("/ \(fmtTime(model.tlDuration, frac: true))").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            Divider().frame(height: 16)
            Button { model.bladeAtPlayhead() } label: { Image(systemName: "scissors") }
                .help("Blade: split the clip at the playhead (B or ⌘B). Then click a block and press Delete to remove it.")
                .disabled(model.selectedClip == nil)
            Button { model.addMarker() } label: { Image(systemName: "bookmark") }
                .help("Add a marker at the playhead (M). Double-click a marker to name it; right-click to delete.")
            Button { model.toggleGrab() } label: {
                Image(systemName: model.playheadIsGrabbed ? "camera.fill" : "camera").foregroundStyle(model.playheadIsGrabbed ? Brand.gold : Color.primary)
            }
            .help(model.playheadIsGrabbed ? "This frame is grabbed. Click to un-grab it (G)."
                  : "Grab this frame (G): mark it to save as a picture. Save them all from under the clip settings.")
            Button { Task { await model.saveFrameAsking() } } label: { Image(systemName: "square.and.arrow.down.on.square") }
                .help("Save this frame as a picture now… (⇧⌘S)")
            Button { model.setRangeIn() } label: { Text("I").font(.callout.weight(.bold).monospaced()) }
                .help("Range starts at the playhead (I)")
            Button { model.setRangeOut() } label: { Text("O").font(.callout.weight(.bold).monospaced()) }
                .help("Range ends at the playhead (O)")
            Divider().frame(height: 16)
            toggle("Snapping", "arrow.left.and.line.vertical.and.arrow.right", model.snapping, "Snapping (N): edges and selections snap to words, edit points, markers and the playhead") { model.snapping.toggle() }
            toggle("Skimming", "cursorarrow.motionlines", model.skimming, "Skimming (S): hover over the timeline to preview that moment in the viewer") { model.skimming.toggle() }
            toggle("Each source", "waveform", each, "Show a waveform for each sound source (dim = not heard)") { each.toggle() }
            if model.selectedClip == nil && !model.project.speakers.isEmpty && model.tlSel == nil {
                Divider().frame(height: 16)
                Button { model.showSpeakers = true } label: {
                    HStack(spacing: 10) {
                        ForEach(model.project.speakers.indices, id: \.self) { i in
                            HStack(spacing: 4) {
                                Circle().fill(Color(nsColor: speakerColors[i % speakerColors.count])).frame(width: 8, height: 8)
                                Text(model.project.speakers[i].name).font(.caption).lineLimit(1)
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
                .help("Who's talking, by colour — the bar under the picture and the transcript use these colours. Click to rename them or choose their cameras.")
            }
            Spacer(minLength: 8)
            if let sel = model.tlSel {
                Text("\(fmtSpan(sel.upperBound - sel.lowerBound)) \(model.tlSegmentSelected ? "block" : "range")")
                    .font(.caption).foregroundStyle(.secondary).fixedSize()
                if model.selectedClip != nil {
                    Button { model.cutTimelineSelection() } label: { Label(model.tlSegmentSelected ? "Delete block" : "Cut", systemImage: "scissors") }
                        .help("Remove it from the clip; everything after slides up (Delete)")
                } else {
                    Button { model.timelineSelectionToClip() } label: { Label("Make clip", systemImage: "plus.rectangle") }
                        .help("Make a clip from the selected range (C)")
                }
                Button { model.tlSel = nil } label: { Image(systemName: "xmark.circle.fill") }.help("Clear (Esc)")
                Divider().frame(height: 16)
            }
            Button { model.zoomTimeline(by: 1 / 1.6) } label: { Image(systemName: "minus.magnifyingglass") }
                .disabled(model.tlZoom <= 1.001).help("Zoom out (−)")
            Slider(value: Binding(get: { log(max(1, model.tlZoom)) },
                                  set: { v in model.zoomTimeline(by: exp(v) / max(1, model.tlZoom)) }),
                   in: 0...max(0.01, log(max(1.01, model.tlDuration / 0.4))))
                .frame(width: 110).controlSize(.mini)
                .help("Zoom the timeline (or pinch on the trackpad)")
            Button { model.zoomTimeline(by: 1.6) } label: { Image(systemName: "plus.magnifyingglass") }.help("Zoom in (=)")
            Button("Fit") { model.fitTimeline() }.disabled(model.tlZoom <= 1.001).help("Show everything (⇧Z)")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
    }

    func toggle(_ title: String, _ icon: String, _ on: Bool, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .foregroundStyle(on ? Brand.green : Color.secondary)
                .padding(3)
                .background(on ? Brand.green.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 4))
        }
        .help(help + (on ? " — on" : " — off"))
        .accessibilityLabel(title)
    }
}

func fmtSpan(_ s: Double) -> String {
    s < 10 ? String(format: "%.2f s", s) : s < 60 ? String(format: "%.1f s", s) : fmtTime(s)
}

// MARK: - Right-click menus with closures

final class ClosureMenu: NSMenu {
    private final class Item: NSMenuItem {
        var run: () -> Void = {}
        @objc func fire() { run() }
    }
    func add(_ title: String, checked: Bool = false, _ run: @escaping () -> Void) {
        let i = Item(title: title, action: #selector(Item.fire), keyEquivalent: "")
        i.target = i
        i.run = run
        i.state = checked ? .on : .off
        addItem(i)
    }
    func addSeparator() { if let last = items.last, !last.isSeparatorItem { addItem(.separator()) } }
}

// MARK: - Mouse / trackpad handling

/// A transparent AppKit view over the timeline: clicks, drags, hover, scroll, pinch, right-click, cursors.
struct TimelineMouse: NSViewRepresentable {
    var onDown: (CGPoint, NSEvent) -> Void
    var onDrag: (CGPoint) -> Void
    var onUp: (CGPoint, NSEvent) -> Void
    var onMove: (CGPoint) -> Void
    var onExit: () -> Void
    var onScroll: (NSEvent, CGPoint) -> Void
    var onMagnify: (CGFloat, CGPoint) -> Void
    var onMenu: (CGPoint) -> NSMenu?
    var cursor: (CGPoint) -> NSCursor

    func makeNSView(context: Context) -> MouseView { MouseView() }
    func updateNSView(_ v: MouseView, context: Context) {
        v.onDown = onDown; v.onDrag = onDrag; v.onUp = onUp; v.onMove = onMove; v.onExit = onExit
        v.onScroll = onScroll; v.onMagnify = onMagnify; v.onMenu = onMenu; v.cursorFor = cursor
    }

    final class MouseView: NSView {
        var onDown: ((CGPoint, NSEvent) -> Void)?
        var onDrag: ((CGPoint) -> Void)?
        var onUp: ((CGPoint, NSEvent) -> Void)?
        var onMove: ((CGPoint) -> Void)?
        var onExit: (() -> Void)?
        var onScroll: ((NSEvent, CGPoint) -> Void)?
        var onMagnify: ((CGFloat, CGPoint) -> Void)?
        var onMenu: ((CGPoint) -> NSMenu?)?
        var cursorFor: ((CGPoint) -> NSCursor)?
        private var tracking: NSTrackingArea?

        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        func pt(_ e: NSEvent) -> CGPoint { convert(e.locationInWindow, from: nil) }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let t = tracking { removeTrackingArea(t) }
            let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
            addTrackingArea(t); tracking = t
        }
        override func mouseDown(with e: NSEvent) { onDown?(pt(e), e); cursorFor?(pt(e)).set() }
        override func mouseDragged(with e: NSEvent) { onDrag?(pt(e)) }
        override func mouseUp(with e: NSEvent) { onUp?(pt(e), e); cursorFor?(pt(e)).set() }
        override func mouseMoved(with e: NSEvent) { onMove?(pt(e)); cursorFor?(pt(e)).set() }
        override func mouseExited(with e: NSEvent) { onExit?(); NSCursor.arrow.set() }
        override func scrollWheel(with e: NSEvent) { onScroll?(e, pt(e)) }
        override func magnify(with e: NSEvent) { onMagnify?(e.magnification, pt(e)) }
        override func menu(for e: NSEvent) -> NSMenu? { onMenu?(pt(e)) }
    }
}
