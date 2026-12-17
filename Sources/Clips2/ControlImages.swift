import Foundation

/// Pictures laid over a clip, for Claude.
extension Control {

    static func imageInfo(_ m: ProjectModel, _ c: Clip) -> [[String: Any]] {
        (c.images ?? []).enumerated().map { k, o in
            let sp = ImageOverlays.span(o, clip: c)
            var d: [String: Any] = ["number": k + 1, "id": o.id.uuidString, "file": o.label, "path": o.path,
                                    "start": r3(sp.start), "end": r3(sp.end), "recordingTime": r3(o.time),
                                    "fit": o.mode.rawValue, "opacity": r3(o.alpha), "fade": r3(o.fadeTime)]
            if o.mode == .placed {
                d["x"] = r3(o.x); d["y"] = r3(o.y); d["size"] = r3(o.width)
                d["rounded"] = o.isRounded; d["shadow"] = o.hasShadow
                let R = c.format.renderSize
                let b = ImageOverlays.frame(o, renderSize: R).box
                d["boxPixels"] = "\(Int(b.width))×\(Int(b.height)) at \(Int(b.minX)),\(Int(b.minY)) in \(Int(R.width))×\(Int(R.height))"
            }
            if let px = ImageOverlays.pixelSize(o.path) { d["pictureSize"] = "\(Int(px.width))×\(Int(px.height))" }
            else { d["missing"] = true }
            return d
        }
    }

    static func findImage(_ c: Clip, _ v: Any?) throws -> ImageOverlay {
        let os = c.images ?? []
        guard !os.isEmpty else { throw ControlError("Clip \"\(c.title)\" has no pictures over it. Add one with image.add.") }
        if v == nil, os.count == 1 { return os[0] }
        if let n = v as? NSNumber, n.intValue >= 1, n.intValue <= os.count { return os[n.intValue - 1] }
        if let s = v as? String {
            if let i = Int(s), i >= 1, i <= os.count { return os[i - 1] }
            let low = s.lowercased()
            if let o = os.first(where: { $0.id.uuidString.lowercased() == low || (low.count >= 4 && $0.id.uuidString.lowercased().hasPrefix(low)) }) { return o }
            if let o = os.first(where: { $0.label.lowercased() == low }) { return o }
        }
        throw ControlError("Say which picture: {\"image\": number (1–\(os.count)) or id} (see clip_inspect images).")
    }

    static let imageParams = "seconds?: when it appears, seconds into the finished clip; length?: seconds on screen (default 4; \"end\" = to the end of the clip); fit?: \"fill\" (covers the whole frame, cropped) | \"fit\" (the whole picture with a blurred copy behind) | \"placed\" (its own size anywhere in the frame); position?: topLeft|top|topRight|left|middle|right|bottomLeft|bottom|bottomRight (makes it placed); x?, y?: centre as fractions of the frame (0,0 = top left); size?: placed width as a fraction of the frame's width (0.08–1, default 0.5); opacity?: 0.1–1; fade?: seconds to fade in and out (0 = cut, default 0.25); rounded?: true/false; shadow?: true/false"

    static func applyImage(_ o: inout ImageOverlay, _ a: Args, clip c: Clip) throws {
        if let f = a.str("fit")?.lowercased() {
            switch f {
            case "fill", "full", "cover", "fullscreen", "full screen": o.fit = nil
            case "fit", "whole", "contain", "blur", "blurred": o.fit = .fit
            case "placed", "pip", "picture in picture", "free", "logo": o.fit = .placed
            default: throw ControlError("fit is \"fill\", \"fit\" or \"placed\".")
            }
        }
        if let pos = a.str("position") {
            guard let sp = PopupSpot.parse(pos) else { throw ControlError("position is one of: " + PopupSpot.allCases.map { $0.rawValue }.joined(separator: ", ")) }
            (o.x, o.y) = sp.xy
            if !a.has("fit") { o.fit = .placed }
        }
        if let x = a.num("x") { o.x = min(1, max(0, x)); if !a.has("fit") { o.fit = .placed } }
        if let y = a.num("y") { o.y = min(1, max(0, y)); if !a.has("fit") { o.fit = .placed } }
        if let s = a.num("size") { o.size = min(ImageOverlay.maxSize, max(ImageOverlay.minSize, s)); if !a.has("fit") { o.fit = .placed } }
        if let v = a.num("opacity") { let x = min(1, max(0.1, v)); o.opacity = x >= 0.995 ? nil : x }
        if let v = a.num("fade") { o.fade = min(ImageOverlay.maxFade, max(0, v)) }
        if let r = a.bool("rounded") { o.rounded = r ? true : nil }
        if let s = a.bool("shadow") { o.shadow = s ? nil : false }
        let total = c.outputDuration
        let curStart = ImageOverlays.span(o, clip: c).start
        let start = max(0, min(a.num("seconds") ?? curStart, max(0, total - ImageOverlay.minLength)))
        if a.has("seconds") { o.time = c.masterTime(forOutput: start) }
        if a.str("length")?.lowercased() == "end" { o.length = total - start }
        else if let l = a.num("length") { o.length = max(ImageOverlay.minLength, l) }
        o.length = min(o.length, max(ImageOverlay.minLength, total - start))
    }

    static func importPicture(_ m: ProjectModel, _ s: String) throws -> (path: String, name: String) {
        let u = URL(fileURLWithPath: (s as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: u.path) else { throw ControlError("No picture at \(u.path).") }
        return (try ImageOverlays.importFile(u, folder: m.folder), u.lastPathComponent)
    }

    static func saveImages(_ m: ProjectModel, _ c: Clip, _ f: (inout [ImageOverlay]) -> Void) {
        change(m, c.id, rebuild: false) { cl in
            var list = cl.images ?? []
            f(&list)
            cl.images = list.isEmpty ? nil : list
        }
        if m.selectedClipID == c.id { m.refreshImages() }
    }

    static let imageCommands: [ControlCommand] = [
        ControlCommand(id: "image.add", label: "Add Picture over the Clip", menu: "Clip ▸ Add Picture at Playhead… (or drop a picture file on the window)", changesProject: true,
                       params: "{clip?, path: full path to a picture file (png, jpg, heic…), " + imageParams + "}. Default: at the playhead (or the start), 4 s, filling the frame, 0.25 s fades. The clip's sound keeps playing under it; captions and popups stay on top.",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            guard let s = a.str("path") else { throw ControlError("Give the picture: {\"path\": \"/full/path/to/picture.png\"}.") }
            let imp = try importPicture(m, s)
            let showing = c.id == m.selectedClipID
            var o = ImageOverlay(path: imp.path, name: imp.name, time: c.masterTime(forOutput: 0))
            var ad = a.d
            if !a.has("seconds") { ad["seconds"] = showing ? m.engine.time : 0 }
            try applyImage(&o, Args(ad), clip: c)
            saveImages(m, c) { $0.append(o) }
            if showing { m.selectImage(o.id) }
            let fresh = m.project.clips.first { $0.id == c.id } ?? c
            return ["added": (fresh.images?.count ?? 1), "images": imageInfo(m, fresh)]
        }),
        ControlCommand(id: "image.set", label: "Change a Picture over the Clip", menu: "Click a picture (timeline picture lane or viewer) ▸ its settings", changesProject: true,
                       params: "{clip?, image: number (1 = first) or id, path?: a different picture file (keeps timing and place), " + imageParams + "}",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            var o = try findImage(c, a.d["image"])
            if let s = a.str("path") { let imp = try importPicture(m, s); o.path = imp.path; o.name = imp.name }
            try applyImage(&o, a, clip: c)
            saveImages(m, c) { list in if let i = list.firstIndex(where: { $0.id == o.id }) { list[i] = o } }
            let fresh = m.project.clips.first { $0.id == c.id } ?? c
            return ["images": imageInfo(m, fresh)]
        }),
        ControlCommand(id: "image.remove", label: "Delete Picture over the Clip", menu: "Select a picture ▸ Delete", key: "Delete", changesProject: true,
                       params: "{clip?, image: number or id | all: true}",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            if a.bool("all") == true {
                let n = c.images?.count ?? 0
                if m.selectedImage != nil, c.id == m.selectedClipID { m.selectedImage = nil }
                saveImages(m, c) { $0.removeAll() }
                return ["removed": n]
            }
            let o = try findImage(c, a.d["image"])
            if m.selectedImage == o.id { m.selectedImage = nil }
            saveImages(m, c) { $0.removeAll { $0.id == o.id } }
            return ["removed": 1, "left": (c.images?.count ?? 1) - 1]
        }),
    ]
}
