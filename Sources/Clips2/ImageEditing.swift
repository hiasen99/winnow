import Foundation
import AppKit
import QuartzCore

/// A picture being moved / re-timed on the timeline.
struct ImageDrag {
    var id: UUID
    var mode: CaptionDrag.Mode
    var start: Double       // output time when the drag began
    var end: Double
    var anchor: Double      // output time where the mouse went down
}

extension ProjectModel {

    var clipImages: [ImageOverlay] { selectedClip?.images ?? [] }
    func image(_ id: UUID?) -> ImageOverlay? { id.flatMap { i in clipImages.first { $0.id == i } } }

    /// Start / end of a picture in the clip showing (output time).
    func imageSpan(_ o: ImageOverlay) -> (start: Double, end: Double) {
        guard let c = selectedClip else { return (0, 0) }
        return ImageOverlays.span(o, clip: c)
    }

    // MARK: adding, changing, removing

    /// Pictures laid over the clip from the playhead (or `at`, seconds into the clip), one after another. Returns their ids.
    @discardableResult
    func addImages(_ urls: [URL], at out: Double? = nil, length: Double = 4, fit: ImageFit? = nil) -> [UUID] {
        guard let c = selectedClip else {
            notice = "Open a clip first: a picture goes over a clip."
            return []
        }
        let total = c.outputDuration
        var t = max(0, min(out ?? engine.time, max(0, total - ImageOverlay.minLength)))
        var made: [ImageOverlay] = [], failed: [String] = []
        for u in urls {
            do {
                let path = try ImageOverlays.importFile(u, folder: folder)
                let len = max(ImageOverlay.minLength, min(length, total - t))
                var o = ImageOverlay(path: path, name: u.lastPathComponent, time: c.masterTime(forOutput: t))
                o.length = len
                o.fit = fit
                made.append(o)
                t = min(t + len, max(0, total - ImageOverlay.minLength))
            } catch { failed.append(u.lastPathComponent) }
        }
        if !made.isEmpty {
            updateClip(rebuild: false) { $0.images = ($0.images ?? []) + made }
            refreshImages()
            selectImage(made[0].id, show: true)
        }
        if !failed.isEmpty { errorText = "Couldn't read " + failed.joined(separator: ", ") + " as a picture." }
        return made.map { $0.id }
    }

    func chooseImageToAdd(at out: Double? = nil) {
        guard selectedClip != nil else { notice = "Open a clip first: a picture goes over a clip."; return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image]
        panel.message = "Pick a picture to lay over the clip at the playhead (the sound keeps playing under it)"
        panel.prompt = "Add"
        if panel.runModal() == .OK { addImages(panel.urls, at: out) }
    }

    /// Swaps the file a picture shows, keeping its timing and placing.
    func replaceImageAsking(_ id: UUID) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = "Pick the picture to show instead"
        panel.prompt = "Use"
        guard panel.runModal() == .OK, let u = panel.url else { return }
        replaceImage(id, with: u)
    }

    func replaceImage(_ id: UUID, with u: URL) {
        do {
            let path = try ImageOverlays.importFile(u, folder: folder)
            updateImage(id) { $0.path = path; $0.name = u.lastPathComponent }
        } catch { errorText = error.localizedDescription }
    }

    func updateImage(_ id: UUID, live: Bool = false, _ change: (inout ImageOverlay) -> Void) {
        guard let i = clipIndex, let k = project.clips[i].images?.firstIndex(where: { $0.id == id }) else { return }
        if live { liveEdit { change(&$0.clips[i].images![k]) } }
        else { edit(rebuild: false) { change(&$0.clips[i].images![k]) } }
        refreshImages()
    }

    func removeImage(_ id: UUID) {
        guard let i = clipIndex else { return }
        if selectedImage == id { selectedImage = nil }
        edit(rebuild: false) { p in
            p.clips[i].images?.removeAll { $0.id == id }
            if p.clips[i].images?.isEmpty == true { p.clips[i].images = nil }
        }
        refreshImages()
    }

    func duplicateImage(_ id: UUID) {
        guard let c = selectedClip, var o = image(id) else { return }
        let sp = ImageOverlays.span(o, clip: c)
        o.id = UUID()
        let start = min(sp.end, max(0, c.outputDuration - o.length))
        o.time = c.masterTime(forOutput: start)
        o.length = min(o.length, c.outputDuration - start)
        updateClip(rebuild: false) { $0.images = ($0.images ?? []) + [o] }
        refreshImages()
        selectImage(o.id, show: true)
    }

    /// Starts the picture at the playhead.
    func moveImageToPlayhead(_ id: UUID) { setImageStart(id, out: engine.time) }

    func setImageStart(_ id: UUID, out: Double) {
        guard let c = selectedClip, let o = image(id) else { return }
        let start = max(0, min(out, c.outputDuration - ImageOverlay.minLength))
        updateImage(id) { $0.time = c.masterTime(forOutput: start); $0.length = min(o.length, c.outputDuration - start) }
    }

    /// Makes it run to the end of the clip.
    func extendImageToEnd(_ id: UUID) {
        guard let c = selectedClip, let o = image(id) else { return }
        let sp = ImageOverlays.span(o, clip: c)
        updateImage(id) { $0.length = max(ImageOverlay.minLength, c.outputDuration - sp.start) }
    }

    /// Picks a picture: its settings show on the right and the viewer goes to it.
    func selectImage(_ id: UUID?, show: Bool = false) {
        selectedImage = id
        guard let id else { return }
        selectedPopup = nil
        selectedCaption = nil
        showThumbnail = false
        if show, let o = image(id) {
            let sp = imageSpan(o)
            if engine.time < sp.start + 0.02 || engine.time > sp.end - 0.05 {
                engine.pause()
                engine.seek(min(sp.start + min(0.5, (sp.end - sp.start) / 2), sp.end - 0.05))
            }
        }
    }

    // MARK: the viewer

    /// Swaps just the pictures in the viewer (no reload of the picture). Falls back to a full rebuild.
    func refreshImages() {
        guard let c = selectedClip else { return }
        guard let root = engine.captionLayer, let b = engine.built else { rebuild(); return }
        let new = ImageOverlays.layer(clip: c, renderSize: b.renderSize, total: b.duration)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let old = root.sublayers?.first(where: { $0.name == "images" }) { root.replaceSublayer(old, with: new) }
        else { root.insertSublayer(new, at: 0) }
        CATransaction.commit()
        engine.overlayChanged()
    }

    /// The picture under a point in the viewer (render pixels, top-left origin), the picked one first.
    func imageAt(render pt: CGPoint) -> (id: UUID, movable: Bool)? {
        guard let c = selectedClip else { return nil }
        let vis = ImageOverlays.visible(clip: c, renderSize: engine.renderSize, at: engine.time)
        if let s = selectedImage, let hit = vis.first(where: { $0.id == s }), hit.rect.contains(pt) { return (s, hit.movable) }
        return vis.last { $0.rect.contains(pt) }.map { ($0.id, $0.movable) }
    }

    /// The picked picture's box in the viewer right now (render pixels), if it's on screen.
    var selectedImageRect: CGRect? {
        guard let s = selectedImage, let c = selectedClip else { return nil }
        return ImageOverlays.visible(clip: c, renderSize: engine.renderSize, at: engine.time).first { $0.id == s }?.rect
    }

    /// Dragged in the viewer by (dx, dy) render pixels (y down): one undo step. Only placed pictures move.
    func moveImage(_ id: UUID, dx: CGFloat, dy: CGFloat) {
        guard let o = image(id), o.mode == .placed else { return }
        let R = engine.renderSize
        let box = ImageOverlays.frame(o, renderSize: R).box
        var q = o
        q.x = Double((box.midX + dx) / R.width); q.y = Double((box.midY + dy) / R.height)
        let nb = ImageOverlays.frame(q, renderSize: R).box       // kept inside the frame
        updateImage(id) { $0.x = Double(nb.midX / R.width); $0.y = Double(nb.midY / R.height) }
    }

    func placeImage(_ id: UUID, at spot: PopupSpot) {
        let (x, y) = spot.xy
        updateImage(id) { $0.x = x; $0.y = y; if $0.fit != .placed { $0.fit = .placed } }
    }

    /// A pinch in the viewer: resizes the picked placed picture when the pinch starts over it. true = handled.
    func pinchImage(at pt: CGPoint, by g: CGFloat, phase: NSEvent.Phase) -> Bool {
        if phase == .began || !imagePinching {
            guard phase == .began || phase == [], let s = selectedImage, let o = image(s), o.mode == .placed,
                  let r = selectedImageRect, r.insetBy(dx: -20, dy: -20).contains(pt) else { return false }
            imagePinching = true
            beginGesture()
        }
        if let s = selectedImage, let o = image(s) {
            let v = min(ImageOverlay.maxSize, max(ImageOverlay.minSize, o.width * Double(1 + g)))
            updateImage(s, live: true) { $0.size = v }
        }
        if phase == .ended || phase == .cancelled { imagePinching = false; endGesture() }
        return true
    }

    // MARK: the timeline

    func beginImageDrag(_ id: UUID, mode: CaptionDrag.Mode, atOutput t: Double) {
        guard let o = image(id) else { return }
        let sp = imageSpan(o)
        imageDrag = ImageDrag(id: id, mode: mode, start: sp.start, end: sp.end, anchor: t)
        beginGesture()
        selectImage(id)
        engine.pause()
    }

    func updateImageDrag(toOutput t: Double, spp: Double) {
        guard let d = imageDrag, let c = selectedClip else { return }
        let total = c.outputDuration
        let tol = 8 * spp
        var s = d.start, e = d.end
        switch d.mode {
        case .move:
            let len = d.end - d.start
            s = d.start + (t - d.anchor)
            let snapped = snapOutput(s, tol: tol)
            if snapped != s { s = snapped } else {
                let se = snapOutput(s + len, tol: tol); s = se - len
            }
            s = max(0, min(s, total - len)); e = s + len
        case .start:
            s = max(0, min(snapOutput(t, tol: tol), d.end - ImageOverlay.minLength))
        case .end:
            e = min(total, max(snapOutput(t, tol: tol), d.start + ImageOverlay.minLength))
        }
        let master = c.masterTime(forOutput: s)
        updateImage(d.id, live: true) { $0.time = master; $0.length = e - s }
        engine.seek(d.mode == .end ? max(s, e - 0.05) : min(s + 0.02, e - 0.05))
    }

    func endImageDrag() {
        imageDrag = nil
        endGesture()
    }
}
