import Foundation

/// Editing commands for Claude: clips, trims, camera, sound, framing, speakers.
/// Each is one Undo step. Times are seconds in the full recording unless a parameter says otherwise.
/// They work on any clip (the "clip" parameter, default: the one showing) without changing what's on screen.
extension Control {

    // MARK: Helpers

    static func targetClip(_ m: ProjectModel, _ a: Args) throws -> Clip {
        if a.has("clip") { return try findClip(m, a.d["clip"]) }
        guard let c = m.selectedClip else { throw ControlError("Say which clip: {\"clip\": number, id or title} (no clip is showing).") }
        return c
    }

    /// One Undo step that changes one clip.
    static func change(_ m: ProjectModel, _ id: UUID, rebuild: Bool = true, _ f: (inout Clip) -> Void) {
        guard let i = m.project.clips.firstIndex(where: { $0.id == id }) else { return }
        m.edit(rebuild: rebuild && m.selectedClipID == id) { p in
            f(&p.clips[i])
            p.clips[i].normalizeRanges()
        }
    }

    static func clipRef(_ m: ProjectModel, _ id: UUID) -> [String: Any] {
        guard let i = m.project.clips.firstIndex(where: { $0.id == id }) else { return ["id": id.uuidString] }
        let c = m.project.clips[i]
        return ["number": i + 1, "id": c.id.uuidString, "title": c.title, "start": r3(c.start), "end": r3(c.end),
                "length": r3(c.outputDuration), "blocks": c.segments.count]
    }

    /// Start of the nearest word (within 1 s), with the same small lead-in the app uses.
    static func snapStart(_ t: Double, _ ws: [Word]) -> Double {
        guard let i = ws.indices.filter({ abs(ws[$0].start - t) <= 1.0 }).min(by: { abs(ws[$0].start - t) < abs(ws[$1].start - t) }) else { return t }
        let prevEnd = i > 0 ? ws[i - 1].end : 0
        return max(prevEnd, ws[i].start - 0.12)
    }
    /// End of the nearest word (within 1 s), plus a short tail.
    static func snapEnd(_ t: Double, _ ws: [Word]) -> Double {
        guard let i = ws.indices.filter({ abs(ws[$0].end - t) <= 1.0 }).min(by: { abs(ws[$0].end - t) < abs(ws[$1].end - t) }) else { return t }
        let nextStart = i + 1 < ws.count ? ws[i + 1].start : ws[i].end + 1
        return min(nextStart, ws[i].end + 0.25)
    }

    static func titleFor(_ p: Project, _ s: Double, _ e: Double) -> String {
        let t = p.words.filter { !$0.isHidden && $0.start >= s - 0.05 && $0.end <= e + 0.05 }.prefix(8).map { $0.text }.joined(separator: " ")
        let tt = t.trimmingCharacters(in: CharacterSet(charactersIn: ",.;:-–— "))
        return tt.isEmpty ? "Clip at \(fmtTime(s))" : tt
    }

    static func parseFormat(_ s: String) throws -> ClipFormat {
        switch s.lowercased().replacingOccurrences(of: " ", with: "") {
        case "9:16", "vertical", "portrait", "reel", "reels", "short", "shorts", "tiktok": return .vertical
        case "1:1", "square": return .square
        case "16:9", "horizontal", "landscape", "wide", "youtube": return .horizontal
        default: throw ControlError("Format is \"9:16\", \"1:1\" or \"16:9\".")
        }
    }

    private static func key(_ s: String) -> String {
        var k = s.lowercased().replacingOccurrences(of: " ", with: "")
        for pre in ["camera", "angle", "cam"] where k.hasPrefix(pre) && k.count > pre.count { k = String(k.dropFirst(pre.count)); break }
        return k
    }
    /// A source by its name: "A", "Angle B", "camera c", "Mic 1", "mic2".
    static func sourceIndex(_ p: Project, _ s: String) -> Int? {
        let k = key(s)
        return p.angles.indices.first { key(p.angles[$0].shortName) == k || key(p.angles[$0].name) == k }
    }
    static func sourceNames(_ p: Project, video: Bool? = nil) -> String {
        p.angles.filter { video == nil || $0.isVideo == video! }.map { $0.shortName }.joined(separator: ", ")
    }

    /// nil = automatic (follow the speaker). Also accepts a speaker's name: that speaker's camera.
    static func cameraIndex(_ p: Project, _ v: Any?) throws -> Int? {
        guard let s = (v as? String) ?? (v as? NSNumber)?.stringValue, !s.isEmpty else {
            throw ControlError("Pass {\"camera\": \(sourceNames(p, video: true).split(separator: ",").map { "\"\($0.trimmingCharacters(in: .whitespaces))\"" }.joined(separator: ", ")) or \"auto\"}.")
        }
        if ["auto", "automatic", "speaker", "follow"].contains(s.lowercased()) { return nil }
        if let i = sourceIndex(p, s), p.angles[i].isVideo { return i }
        if let code = stackCodeFor(p, s) { return code }
        if let sp = p.speakers.first(where: { $0.name.lowercased() == s.lowercased() }) { return sp.angle }
        throw ControlError("No camera called \"\(s)\". Cameras: \(sourceNames(p, video: true))" + (p.stackCodes.isEmpty ? "" : ", stacked looks: " + p.stackCodes.map { p.cameraName($0) }.joined(separator: ", ")) + ", or \"auto\".")
    }

    /// A stacked look by name: "A/B", "A over B", "stack 2", "stacked A/B", or "stack" (the first one).
    static func stackCodeFor(_ p: Project, _ s: String) -> Int? {
        var k = s.lowercased().replacingOccurrences(of: " ", with: "")
        var said = false
        for pre in ["stacked", "stack", "look"] where k.hasPrefix(pre) { k = String(k.dropFirst(pre.count)); said = true; break }
        if k.isEmpty { return said ? p.stackCodes.first : nil }
        if said, let n = Int(k) { let code = Project.stackCode(n - 1); return p.stack(code: code) != nil ? code : nil }
        for code in p.stackCodes {
            guard let st = p.stack(code: code) else { continue }
            let t = key(p.angles[st.top].shortName), b = key(p.angles[st.bottom].shortName)
            if ["\(t)/\(b)", "\(t)over\(b)", "\(t)+\(b)", "\(t)on\(b)", "\(t)above\(b)"].contains(k) { return code }
        }
        return nil
    }
    /// top / bottom for stack.add: one real camera (nil = not given).
    static func stackCamera(_ p: Project, _ a: Args, _ key: String) throws -> Int? {
        guard a.has(key) else { return nil }
        guard let i = try cameraIndex(p, a.d[key]), p.angles.indices.contains(i) else { throw ControlError("\(key) has to be one camera: \(sourceNames(p, video: true)).") }
        return i
    }
    /// seam / line / lineColor for stack.add and stack.set.
    static func applyStackLook(_ m: ProjectModel, _ id: UUID, _ a: Args) throws {
        var seam: Double? = nil, line: Double?? = nil, color: RGBA? = nil
        if let s = a.num("seam") { seam = min(CameraStack.splitRange.upperBound, max(CameraStack.splitRange.lowerBound, s)) }
        if let s = a.str("line")?.lowercased() {
            switch s {
            case "none", "off", "no": line = Double??.some(nil)
            case "thin": line = Double??.some(0.004)
            case "thick": line = Double??.some(0.012)
            default:
                guard let v = Double(s) else { throw ControlError("line is \"none\", \"thin\", \"thick\" or a thickness 0…0.03.") }
                line = Double??.some(v > 0 ? min(0.03, v) : nil)
            }
        } else if let v = a.num("line") { line = Double??.some(v > 0 ? min(0.03, v) : nil) }
        if let hex = a.str("lineColor") {
            var h = hex.trimmingCharacters(in: .whitespaces); if h.hasPrefix("#") { h.removeFirst() }
            guard h.count == 6, let n = Int(h, radix: 16) else { throw ControlError("lineColor is \"#RRGGBB\".") }
            color = RGBA(r: Double((n >> 16) & 255) / 255, g: Double((n >> 8) & 255) / 255, b: Double(n & 255) / 255)
        }
        guard seam != nil || line != nil || color != nil else { return }
        m.changeStack(id) { s in
            if let seam { s.split = abs(seam - 0.5) < 0.001 ? nil : seam }
            if let line { s.line = line }
            if let color { s.lineColor = color }
        }
    }
    /// A stacked look for the stack.* commands: {look: "A/B" | number (1 = first)}.
    static func stackArg(_ p: Project, _ v: Any?) throws -> (index: Int, stack: CameraStack) {
        let list = p.stackList
        guard !list.isEmpty else { throw ControlError("This project has no stacked looks yet (stack.add makes one).") }
        if v == nil, list.count == 1 { return (0, list[0]) }
        if let n = (v as? NSNumber)?.intValue ?? (v as? String).flatMap({ Int($0) }) {
            guard list.indices.contains(n - 1) else { throw ControlError("Stacked looks are numbered 1–\(list.count).") }
            return (n - 1, list[n - 1])
        }
        if let s = v as? String, let code = stackCodeFor(p, s.lowercased().hasPrefix("stack") ? s : "stack" + s) ?? stackCodeFor(p, s) {
            let k = code - CameraStack.firstCode
            return (k, list[k])
        }
        throw ControlError("Say which stacked look: {\"look\": number or \"A/B\"}. Looks: " + list.indices.map { "\($0 + 1) = \(p.cameraName(Project.stackCode($0)))" }.joined(separator: ", ") + ".")
    }
    static func stackList(_ p: Project) -> [[String: Any]] {
        p.stackList.enumerated().map { k, s -> [String: Any] in
            let code = Project.stackCode(k)
            var e: [String: Any] = ["number": k + 1, "camera": p.cameraName(code), "top": p.cameraName(s.top), "bottom": p.cameraName(s.bottom),
                                    "seam": r3(s.seam), "line": s.lineThickness > 0 ? r3(s.lineThickness) as Any : "none"]
            if s.lineThickness > 0 { e["lineColor"] = String(format: "#%02X%02X%02X", Int(s.lineRGBA.r * 255), Int(s.lineRGBA.g * 255), Int(s.lineRGBA.b * 255)) }
            if p.stack(code: code) == nil { e["problem"] = "needs two different cameras" }
            return e
        }
    }
    static func stackFramingInfo(_ m: ProjectModel, _ c: Clip) -> [[String: Any]] {
        let p = m.project
        return p.stackCodes.compactMap { code -> [String: Any]? in
            guard let s = p.stack(code: code) else { return nil }
            func part(_ top: Bool) -> [String: Any] {
                let f = c.stackPartFraming(s, top: top)
                return ["camera": p.cameraName(top ? s.top : s.bottom), "x": r3(f.x), "y": r3(f.y), "zoom": r3(f.zoom),
                        "own": c.stackPartIsOwn(s, top: top)]
            }
            let own = c.stackFramingIndex(s.id).flatMap { c.stackFraming?[$0].captionY }
            return ["look": p.cameraName(code), "top": part(true), "bottom": part(false),
                    "captionHeight": own.map { r3($0) as Any } ?? "on the seam (\(r3(s.seam)))"]
        }
    }

    static func soundList(_ p: Project, _ v: Any?) throws -> [Bool] {
        let n = p.angles.count
        var names: [String] = []
        if let arr = v as? [Any] {
            names = arr.map { "\($0)" }
        } else if let s = v as? String {
            switch s.lowercased().trimmingCharacters(in: .whitespaces) {
            case "default", "auto", "normal": return p.defaultMix.on
            case "silent", "none", "mute", "nothing": return Array(repeating: false, count: n)
            case "all", "everything": return p.angles.map { $0.hasAudio }
            default: names = s.split(whereSeparator: { $0 == "," || $0 == "+" || $0 == "&" }).map { String($0) }
            }
        } else {
            throw ControlError("Pass {\"hear\": [\"Mic 1\", \"Mic 2\"]} or \"default\" / \"silent\" / \"all\". Sources: \(sourceNames(p)).")
        }
        var on = Array(repeating: false, count: n)
        for nm in names {
            guard let i = sourceIndex(p, nm.trimmingCharacters(in: .whitespaces)) else {
                throw ControlError("No source called \"\(nm)\". Sources: \(sourceNames(p)).")
            }
            guard p.angles[i].hasAudio else { throw ControlError("\(p.angles[i].shortName) has no sound.") }
            on[i] = true
        }
        return on
    }

    static func angleAt(_ c: Clip, _ t: Double) -> Int? {
        if let s = c.switches.sorted(by: { $0.time < $1.time }).last(where: { $0.time <= t + 1e-6 }) { return s.angle }
        return nil
    }

    static func speakerIndex(_ p: Project, _ v: Any?) throws -> Int {
        if let n = v as? NSNumber {
            let i = n.intValue - 1
            guard p.speakers.indices.contains(i) else { throw ControlError("Speakers are numbered 1–\(p.speakers.count).") }
            return i
        }
        if let s = v as? String {
            if let n = Int(s), p.speakers.indices.contains(n - 1) { return n - 1 }
            if let i = p.speakers.firstIndex(where: { $0.name.lowercased() == s.lowercased() }) { return i }
        }
        throw ControlError("Say which speaker: number (1 = first) or current name. Speakers: " + p.speakers.map { $0.name }.joined(separator: ", ") + ".")
    }

    /// The shot (one camera between two cuts) containing master time t.
    static func shot(_ m: ProjectModel, _ c: Clip, at t: Double) throws -> EditPiece {
        let pcs = Schedule.pieces(project: m.project, clip: c, auto: m.auto)
        guard let pc = pcs.first(where: { t >= $0.masterStart - 1e-4 && t < $0.masterStart + $0.duration })
                ?? pcs.last(where: { abs($0.masterStart + $0.duration - t) < 1e-3 }) else {
            throw ControlError("No shot at \(fmtTime(t, frac: true)) in \"\(c.title)\" (that moment isn't in the clip). clip_inspect lists the shots.")
        }
        return pc
    }

    /// framing.set with "shot": frame one shot on its own.
    static func frameShot(_ m: ProjectModel, _ c: Clip, _ a: Args) throws -> String {
        guard let t = a.num("shot") else { throw ControlError("'shot' is a time in the recording (seconds) inside the shot.") }
        let pc = try shot(m, c, at: t)
        let span = "\(fmtTime(pc.masterStart, frac: true))–\(fmtTime(pc.masterStart + pc.duration, frac: true))"
        let cam = angleName(pc.angle, m.project)
        if a.bool("reset") == true {
            change(m, c.id) { clip in
                if let k = clip.shotFramingIndex(start: pc.masterStart, end: pc.masterStart + pc.duration, angle: pc.angle) {
                    clip.shotFraming?.remove(at: k)
                    if clip.shotFraming?.isEmpty == true { clip.shotFraming = nil }
                }
            }
            return "The \(cam) shot at \(span) uses camera \(cam)'s framing again."
        }
        if a.has("captionHeight") { throw ControlError("Caption height is set per camera, not per shot: use framing.set with camera and captionHeight.") }
        var f = c.framing(forShotFrom: pc.masterStart, to: pc.masterStart + pc.duration, angle: pc.angle)
        if let z = a.num("zoom") { let zr = m.zoomRange(angle: pc.angle, format: c.format); f.zoom = min(zr.upperBound, max(zr.lowerBound, z)) }
        if a.str("zoom")?.lowercased() == "fit" { f.zoom = m.fitZoom(angle: pc.angle, format: c.format) }
        let lim = m.framingLimits(angle: pc.angle, format: c.format, zoom: f.zoom)
        if let u = a.num("leftRight") { f.x = lim.x.upperBound - min(1, max(0, u)) * (lim.x.upperBound - lim.x.lowerBound) }
        if let u = a.num("downUp") { f.y = lim.y.lowerBound + min(1, max(0, u)) * (lim.y.upperBound - lim.y.lowerBound) }
        f.x = min(lim.x.upperBound, max(lim.x.lowerBound, f.x)); f.y = min(lim.y.upperBound, max(lim.y.lowerBound, f.y))
        let set = f
        change(m, c.id) { clip in
            var list = clip.shotFraming ?? []
            if let k = clip.shotFramingIndex(start: pc.masterStart, end: pc.masterStart + pc.duration, angle: pc.angle) {
                list[k].x = set.x; list[k].y = set.y; list[k].zoom = set.zoom
            } else {
                list.append(ShotFraming(time: pc.masterStart + pc.duration / 2, angle: pc.angle, x: set.x, y: set.y, zoom: set.zoom))
            }
            clip.shotFraming = list
        }
        return "The \(cam) shot at \(span) in \"\(c.title)\" has its own framing: zoom \(String(format: "%.2f", set.zoom))×, centre x \(String(format: "%.2f", set.x)) y \(String(format: "%.2f", set.y)). Other \(cam) shots keep the camera's framing."
    }

    static func newClip(_ m: ProjectModel, _ a: Args) throws -> Clip {
        let p = m.project
        guard let s0 = a.num("start"), let e0 = a.num("end"), e0 > s0 else {
            throw ControlError("Each clip needs start and end in seconds of the recording, start before end.")
        }
        var s = s0, e = e0
        if a.bool("snap") ?? true { s = snapStart(s0, p.words); e = snapEnd(e0, p.words) }
        s = max(0, s); e = min(p.masterDuration, e)
        guard e > s + 0.5 else { throw ControlError("That clip would be shorter than half a second.") }
        let title = a.str("title")?.trimmingCharacters(in: .whitespacesAndNewlines)
        var c = p.newClip(title: (title?.isEmpty == false ? title! : titleFor(p, s, e)), start: s, end: e)
        if let n = a.str("note") ?? a.str("why") { c.note = n }
        if let sc = a.num("score") { c.score = sc }
        if let f = a.str("format") { c.format = try parseFormat(f) }
        return c
    }

    // MARK: Commands

    static let editCommands: [ControlCommand] = [

        // Clips

        ControlCommand(id: "clip.create", label: "New Clip", menu: "Clip ▸ Make Clip from Selection", key: "⌘K / C", changesProject: true,
                       params: "{start, end: seconds in the recording (snapped to the nearest word start/end unless snap:false); title?; note?; score? (1–10); format? \"9:16\"|\"1:1\"|\"16:9\" (default 9:16); show?: true to open it}",
                       enabled: { hasProject($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try newClip(m, a)
            m.edit(rebuild: false) { $0.clips.append(c) }
            if a.bool("show") == true { m.select(clip: c.id) }
            return clipRef(m, c.id)
        }),
        ControlCommand(id: "clip.createMany", label: "Add Clips (clip finder)", menu: "Toolbar ✦ Find Clips", changesProject: true,
                       params: "{clips: [{start, end, title, note?, score?, format?}, …]; snap?: false to keep exact times}. One Undo step for all. To find clips: read transcript_read, pick complete standalone moments, then add them here.",
                       enabled: { hasProject($0) },
                       run: { app, a in
            let m = try model(app)
            guard let list = a.d["clips"] as? [[String: Any]], !list.isEmpty else { throw ControlError("Pass {\"clips\": [{\"start\":…, \"end\":…, \"title\":…}, …]}.") }
            var made: [Clip] = []
            var problems: [String] = []
            for (k, item) in list.enumerated() {
                var d = item
                if d["snap"] == nil, let sn = a.d["snap"] { d["snap"] = sn }
                do { made.append(try newClip(m, Args(d))) } catch { problems.append("#\(k + 1): \(error)") }
            }
            guard !made.isEmpty else { throw ControlError("No clips added. " + problems.joined(separator: " ")) }
            m.edit(rebuild: false) { $0.clips.append(contentsOf: made) }
            var out: [String: Any] = ["added": made.map { clipRef(m, $0.id) }]
            if !problems.isEmpty { out["skipped"] = problems }
            return out
        }),
        ControlCommand(id: "clip.rename", label: "Rename Clip", menu: "Clip list ▸ right-click ▸ Rename…", changesProject: true,
                       params: "{clip?, title}",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            guard let t = a.str("title")?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { throw ControlError("Pass {\"title\": \"…\"}.") }
            m.renameClip(c.id, to: t)
            return clipRef(m, c.id)
        }),
        ControlCommand(id: "clip.mark", label: "Mark Clip Use / Rejected", menu: "Clip ▸ Mark as Use / Rejected", key: "U / X", changesProject: true,
                       params: "{clip?, mark: \"use\" | \"rejected\" | \"none\"} (shown as Use in the app; project_inspect reports it as \"used\")",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            let s: ClipStatus?
            switch (a.str("mark") ?? "").lowercased() {
            case "used", "use", "keep", "favorite", "favourite": s = .used
            case "rejected", "reject", "no": s = .rejected
            case "none", "clear", "unmarked", "": s = nil
            default: throw ControlError("mark is \"used\", \"rejected\" or \"none\".")
            }
            m.setStatus(s, for: c.id)
            return "Clip \"\(c.title)\" is now \(s?.rawValue ?? "unmarked")."
        }),
        ControlCommand(id: "clip.note", label: "Clip Note / Score", menu: "Clip inspector", changesProject: true,
                       params: "{clip?, note?, score?: 1–10 (or null to clear)}",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            change(m, c.id, rebuild: false) { clip in
                if let n = a.str("note") { clip.note = n }
                if a.d["score"] is NSNull { clip.score = nil } else if let sc = a.num("score") { clip.score = sc }
            }
            return clipRef(m, c.id)
        }),
        ControlCommand(id: "clip.delete", label: "Delete Clip", menu: "Clip list ▸ right-click ▸ Delete", changesProject: true,
                       params: "{clip}",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            guard a.has("clip") else { throw ControlError("Say which clip to delete: {\"clip\": number, id or title}.") }
            let c = try findClip(m, a.d["clip"])
            m.deleteClip(c.id)
            return "Deleted \"\(c.title)\". edit.undo brings it back."
        }),
        ControlCommand(id: "clip.duplicate", label: "Duplicate Clip", menu: "Clip list ▸ right-click ▸ Duplicate", changesProject: true,
                       params: "{clip?, title?}",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            var d = c; d.id = UUID(); d.created = Date()
            d.title = a.str("title") ?? (c.title + " (copy)")
            let at = (m.project.clips.firstIndex { $0.id == c.id } ?? (m.project.clips.count - 1)) + 1
            m.edit(rebuild: false) { $0.clips.insert(d, at: min(at, $0.clips.count)) }
            return clipRef(m, d.id)
        }),
        ControlCommand(id: "clip.trim", label: "Trim Clip Start / End", menu: "Timeline (drag the clip's ends)", key: "⌥[ / ⌥]", changesProject: true,
                       params: "{clip?, start?, end?: new seconds in the recording (snapped to words unless snap:false); or startBy?, endBy?: seconds to move each end (negative = earlier)}",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            let ws = m.project.words, snap = a.bool("snap") ?? true
            var s: Double? = a.num("start") ?? a.num("startBy").map { c.start + $0 }
            var e: Double? = a.num("end") ?? a.num("endBy").map { c.end + $0 }
            guard s != nil || e != nil else { throw ControlError("Pass start and/or end (or startBy / endBy).") }
            if snap { s = s.map { snapStart($0, ws) }; e = e.map { snapEnd($0, ws) } }
            s = s.map { max(0, $0) }; e = e.map { min(m.project.masterDuration, $0) }
            guard (e ?? c.end) > (s ?? c.start) + 0.3 else { throw ControlError("The start has to stay before the end.") }
            change(m, c.id) { clip in
                if let s { clip.setRecordingStart(s) }
                if let e { clip.setRecordingEnd(e) }
            }
            return clipRef(m, c.id)
        }),
        ControlCommand(id: "clip.cut", label: "Cut a Stretch Out of a Clip", menu: "Timeline (select a block, Delete)", changesProject: true,
                       params: "{clip?, from, to: seconds in the recording, inside the clip (snapped to words unless snap:false)}",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            guard var f = a.num("from"), var t = a.num("to"), t > f else { throw ControlError("Pass {\"from\": …, \"to\": …} in recording seconds.") }
            if a.bool("snap") ?? true {
                // cut from just before a word to just before the next kept word
                let ws = m.project.words
                if let i = ws.indices.filter({ abs(ws[$0].start - f) <= 1.0 }).min(by: { abs(ws[$0].start - f) < abs(ws[$1].start - f) }) { f = max(i > 0 ? ws[i - 1].end : 0, ws[i].start - 0.02) }
                if let i = ws.indices.filter({ abs(ws[$0].end - t) <= 1.0 }).min(by: { abs(ws[$0].end - t) < abs(ws[$1].end - t) }) { t = i + 1 < ws.count ? max(ws[i].end, ws[i + 1].start - 0.02) : ws[i].end }
            }
            f = max(c.start, f); t = min(c.end, t)
            guard t > f + 0.02 else { throw ControlError("That stretch isn't inside the clip.") }
            var test = c; test.cut(f, t)
            guard test.outputDuration > 0.3 else { throw ControlError("That would cut the whole clip.") }
            change(m, c.id) { $0.cut(f, t) }
            return clipRef(m, c.id)
        }),
        ControlCommand(id: "clip.blade", label: "Blade (split a block)", menu: "Clip ▸ Blade at Playhead", key: "B / ⌘B", changesProject: true,
                       params: "{clip?, at?: recording seconds, or out?: seconds into the finished clip; remove?: true joins the blocks again at that point}",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            let t: Double
            if let o = a.num("out") { t = c.masterTime(forOutput: o) }
            else if let x = a.num("at") { t = x }
            else { throw ControlError("Pass {\"at\": recording seconds} or {\"out\": seconds into the clip}.") }
            if a.bool("remove") == true {
                change(m, c.id) { clip in clip.splits?.removeAll { abs($0 - t) < 0.02 }; if clip.splits?.isEmpty == true { clip.splits = nil } }
            } else {
                guard c.ranges.contains(where: { t > $0.start + 0.05 && t < $0.end - 0.05 }) else {
                    throw ControlError("That moment isn't inside a kept part of the clip (or is right at a block edge).")
                }
                change(m, c.id) { $0.splits = ($0.splits ?? []) + [t] }
            }
            var r = clipRef(m, c.id)
            if let fresh = m.project.clips.first(where: { $0.id == c.id }) {
                r["timelineBlocks"] = fresh.segments.enumerated().map { ["number": $0.offset + 1, "start": r3($0.element.master.start), "end": r3($0.element.master.end), "out": r3($0.element.outStart)] }
            }
            return r
        }),
        ControlCommand(id: "clip.moveBlock", label: "Move a Block (reorder the clip)", menu: "Timeline: click a block, drag it; or right-click ▸ Move Block Earlier / Later", key: "⌥← / ⌥→", changesProject: true,
                       params: "{clip?, block: number (as in clip_inspect timelineBlocks), to: its new number (1 = plays first, last = plays last)}. Blade first (clip.blade) to move only part of a block. Camera, sound, framing and captions of those moments go with it.",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            let segs = c.segments
            guard let b = a.num("block").map({ Int($0) }), b >= 1, b <= segs.count else {
                throw ControlError("Pass {\"block\": 1…\(segs.count)} (the block's number in clip_inspect timelineBlocks).")
            }
            guard let to = a.num("to").map({ Int($0) }), to >= 1, to <= segs.count else {
                throw ControlError("Pass {\"to\": 1…\(segs.count)}: the block's new number.")
            }
            let from = b - 1, p = to - 1
            guard p != from else { return clipRef(m, c.id) }
            guard let new = c.movingSegment(from, before: p > from ? p + 1 : p) else { return clipRef(m, c.id) }
            change(m, c.id) { $0 = new }
            var r = clipRef(m, c.id)
            if let fresh = m.project.clips.first(where: { $0.id == c.id }) {
                r["timelineBlocks"] = fresh.segments.enumerated().map { ["number": $0.offset + 1, "start": r3($0.element.master.start), "end": r3($0.element.master.end), "out": r3($0.element.outStart)] }
                r["playsInOrder"] = fresh.playsInOrder
            }
            return r
        }),
        ControlCommand(id: "clip.tighten", label: "Tighten Clip (pauses, ums, repeats)", menu: "Clip ▸ Tighten Clip…", key: "⌥⌘T", changesProject: true,
                       params: "{clip?, pauseOver? (s, default 0.5: pauses longer than this are shortened), keepPause? (s, default 0.25: what's left), fillers? (um/uh in the transcript), repeats? (\"I I\", \"and-\"), sounds? (short sounds between words the transcript left out), edges? (dead air at start/end) — all default true; dryRun?: true = list the cuts without making them; skip?: [cut numbers from the list to leave alone]}. One Undo step; every cut shows on the timeline and can be put back (clip.restore).",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            var s = TightenSettings()
            if let v = a.num("pauseOver") { s.pauseOver = min(5, max(0.2, v)) }
            if let v = a.num("keepPause") { s.keepPause = min(1, max(0, v)) }
            if let v = a.bool("fillers") { s.fillers = v }
            if let v = a.bool("repeats") { s.repeats = v }
            if let v = a.bool("sounds") { s.sounds = v }
            if let v = a.bool("edges") { s.edges = v }
            var cuts = m.tightenPlan(c, s)
            let skip = Set(((a.d["skip"] as? [Any]) ?? []).compactMap { ($0 as? NSNumber)?.intValue })
            for i in cuts.indices where skip.contains(i + 1) { cuts[i].on = false }
            let list: [[String: Any]] = cuts.enumerated().map { i, x in
                ["number": i + 1, "kind": x.kind.rawValue, "what": x.text, "from": r3(x.start), "to": r3(x.end), "length": r3(x.length),
                 "out": r3(c.outputTime(forMaster: x.start) ?? 0), "on": x.on]
            }
            let total = cuts.filter { $0.on }.reduce(0) { $0 + $1.length }
            if a.bool("dryRun") == true {
                return ["cuts": list, "wouldCut": r3(total), "clipLength": r3(c.outputDuration), "after": r3(c.outputDuration - total)]
            }
            let msg = m.applyTighten(clipID: c.id, cuts)
            return ["result": msg, "cuts": list, "clip": clipRef(m, c.id)]
        }),
        ControlCommand(id: "clip.restore", label: "Put Cut Parts Back", menu: "Clip ▸ Restore", changesProject: true,
                       params: "{clip?, from?, to?: recording seconds; omit both to restore everything between the clip's start and end}",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            let f = max(c.start, a.num("from") ?? c.start), t = min(c.end, a.num("to") ?? c.end)
            change(m, c.id) { $0.restore(f, t) }
            return clipRef(m, c.id)
        }),
        ControlCommand(id: "clip.format", label: "Clip Shape", menu: "Clip inspector ▸ shape", changesProject: true,
                       params: "{clip?, format: \"9:16\" | \"1:1\" | \"16:9\"}",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            let f = try parseFormat(a.str("format") ?? "")
            change(m, c.id) { $0.format = f }
            return "\"\(c.title)\" is now \(f.label)."
        }),

        // Camera

        ControlCommand(id: "camera.set", label: "Use a Camera", menu: "Transport ▸ Camera (Auto / A / B / C / stacked looks)", key: "⌘1 / ⌘2 / ⌘0", changesProject: true,
                       params: "{clip?, camera: \"A\" | \"B\" | … | a stacked look (\"A/B\", \"stack 2\"; see stack.add) | \"auto\" (or a speaker's name = their camera); from?, to?: recording seconds. Without from/to it's the whole clip. With them, only that stretch changes and the camera before 'to' carries on after it.}",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            let cam = try cameraIndex(m.project, a.d["camera"])
            let from = a.num("from").map { max(c.start, $0) }, to = a.num("to").map { min(c.end, $0) }
            if let f = from, let t = to, t <= f { throw ControlError("'to' has to be after 'from'.") }
            change(m, c.id) { clip in
                if from == nil && to == nil {
                    clip.switches = cam.map { [AngleSwitch(time: clip.start, angle: $0)] } ?? []
                } else {
                    clip.setCamera(cam, from: from ?? clip.start, to: to ?? clip.end)
                }
            }
            return ["clip": clipRef(m, c.id),
                    "cameraSwitches": (m.project.clips.first { $0.id == c.id }?.switches ?? []).map { s -> [String: Any] in
                        ["time": r3(s.time), "camera": s.angle.map { angleName($0, m.project) } ?? "auto"] }] as [String: Any]
        }),
        ControlCommand(id: "camera.auto", label: "Camera Back to All-Automatic", menu: "Clip list ▸ right-click", changesProject: true,
                       params: "{clip?}",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            change(m, c.id) { $0.switches = [] }
            return "\"\(c.title)\" follows the speaker again."
        }),
        ControlCommand(id: "camera.fullRecording", label: "Camera for the Full Recording View", menu: "Transport ▸ Camera", changesProject: false,
                       params: "{camera: \"A\" | \"B\" | … | \"auto\"} (only changes what you see on the full recording)",
                       enabled: { hasProject($0) },
                       run: { app, a in
            let m = try model(app)
            let cam = try cameraIndex(m.project, a.d["camera"])
            m.fullViewAngle = cam
            if m.selectedClip == nil { m.rebuild() }
            return "Full recording shows \(cam.map { angleName($0, m.project) } ?? "the speaker (auto)")."
        }),

        // Sound

        ControlCommand(id: "sound.set", label: "Choose What You Hear", menu: "Transport ▸ Sound menu", changesProject: true,
                       params: "{clip?, hear: [\"Mic 1\", \"Mic 2\"] | \"Mic 1 + A\" | \"default\" | \"silent\" | \"all\"; from?, to?: recording seconds (without them: the whole clip)}",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            let on = try soundList(m.project, a.d["hear"])
            let n = m.project.angles.count
            let from = a.num("from").map { max(c.start, $0) }, to = a.num("to").map { min(c.end, $0) }
            if let f = from, let t = to, t <= f { throw ControlError("'to' has to be after 'from'.") }
            change(m, c.id) { clip in
                clip.audio.ensure(n)
                if from == nil && to == nil { clip.audio.on = on; clip.audioSwitches = nil; return }
                clip.setSound(on, ranges: [(from ?? clip.start, to ?? clip.end)])
            }
            let cl = m.project.clips.first { $0.id == c.id } ?? c
            return ["clip": clipRef(m, c.id), "sound": heard(cl.audio.on, m.project),
                    "soundChanges": cl.soundChanges.map { s -> [String: Any] in ["time": r3(s.time), "hear": heard(s.on ?? cl.audio.on, m.project)] }] as [String: Any]
        }),
        ControlCommand(id: "sound.reset", label: "Same Sound for the Whole Clip", menu: "Clip list ▸ right-click", changesProject: true,
                       params: "{clip?} (back to the project's default: the mics if there are any)",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            let d = m.project.defaultMix.on
            change(m, c.id) { clip in clip.audio.ensure(d.count); clip.audio.on = d; clip.audioSwitches = nil }
            return "\"\(c.title)\" uses the default sound: " + heard(d, m.project).joined(separator: " + ") + "."
        }),

        // Stacked looks (two cameras at once, one above the other)

        ControlCommand(id: "stack.add", label: "New Stacked Look", menu: "Transport ▸ Camera ▸ stacked looks button", changesProject: true,
                       params: "{top?: \"A\", bottom?: \"B\" (default: the first pair of cameras that has no look yet), seam?: 0.3…0.7 (where they meet, fraction of the frame from the top; default 0.5), line?: \"none\" | \"thin\" | \"thick\" | thickness 0…0.03, lineColor?: \"#RRGGBB\"}. The look is then a camera choice like A or B (camera.set camera: \"A/B\").",
                       enabled: { ($0.claude?.project.videoIndices.count ?? 0) >= 2 },
                       run: { app, a in
            let m = try model(app)
            let p = m.project
            let t = try stackCamera(p, a, "top"), b = try stackCamera(p, a, "bottom")
            if let t, let b, t == b { throw ControlError("top and bottom have to be two different cameras.") }
            guard m.addStack() != nil else { throw ControlError("A stacked look needs two cameras.") }
            let k = m.project.stackList.count - 1
            let id = m.project.stackList[k].id
            if t != nil || b != nil {
                m.changeStack(id) { s in
                    if let t { if s.bottom == t { s.bottom = s.top }; s.top = t }
                    if let b { if s.top == b { s.top = s.bottom }; s.bottom = b }
                }
            }
            try applyStackLook(m, id, a)
            return ["made": stackList(m.project)[k], "note": "Use it with camera.set {camera: \"\(m.project.cameraName(Project.stackCode(k)))\"}; frame each half per clip with stack.frame."] as [String: Any]
        }),
        ControlCommand(id: "stack.set", label: "Change a Stacked Look", menu: "Stacked looks pop-over", changesProject: true,
                       params: "{look: number or \"A/B\", top?, bottom?: camera (picking the other one's camera swaps them), swap?: true, seam?: 0.3…0.7, line?: \"none\" | \"thin\" | \"thick\" | 0…0.03, lineColor?: \"#RRGGBB\"}. Changes the look in every clip that uses it.",
                       enabled: { !($0.claude?.project.stackList.isEmpty ?? true) },
                       run: { app, a in
            let m = try model(app)
            let p = m.project
            let (k, st) = try stackArg(p, a.d["look"])
            if a.bool("swap") == true { m.swapStack(st.id) }
            for (key, isTop) in [("top", true), ("bottom", false)] where a.has(key) {
                guard let i = try cameraIndex(p, a.d[key]), p.angles.indices.contains(i) else { throw ControlError("\(key) has to be one camera: \(sourceNames(p, video: true)).") }
                m.changeStack(st.id) { s in
                    if isTop { if s.bottom == i { s.bottom = s.top }; s.top = i } else { if s.top == i { s.top = s.bottom }; s.bottom = i }
                }
            }
            try applyStackLook(m, st.id, a)
            return stackList(m.project)[k]
        }),
        ControlCommand(id: "stack.remove", label: "Remove a Stacked Look", menu: "Stacked looks pop-over ▸ trash", changesProject: true,
                       params: "{look: number or \"A/B\"} (wherever a clip used it, the camera goes back to automatic)",
                       enabled: { !($0.claude?.project.stackList.isEmpty ?? true) },
                       run: { app, a in
            let m = try model(app)
            let (_, st) = try stackArg(m.project, a.d["look"])
            m.removeStack(st.id)
            return m.notice ?? "Removed."
        }),
        ControlCommand(id: "stack.frame", label: "Frame a Stacked Look", menu: "Framing… ▸ Stacked", changesProject: true,
                       params: "{clip?, look?: number or \"A/B\" (default: the only one), part: \"top\" | \"bottom\", leftRight?: 0…1, downUp?: 0…1, zoom?: 0.5…2.5 or \"fit\", reset?: true (back to the camera's own left/right position, not zoomed); captionHeight?: 0.15…0.85 or \"seam\" (no part needed)}. Each camera is framed inside its own part of the frame, for this clip.",
                       enabled: { hasClips($0) && !($0.claude?.project.stackList.isEmpty ?? true) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            let (_, st) = try stackArg(m.project, a.d["look"])
            var said: [String] = []
            if let s = a.str("captionHeight"), ["seam", "default", "reset", "none"].contains(s.lowercased()) {
                change(m, c.id) { $0.changeStackFraming(st.id) { $0.captionY = nil } }; said.append("captions on the seam")
            } else if let h = a.num("captionHeight") {
                let y = min(0.85, max(0.15, h))
                change(m, c.id) { $0.changeStackFraming(st.id) { $0.captionY = y } }; said.append(String(format: "captions at %.2f", y))
            }
            if let part = a.str("part")?.lowercased() {
                guard part == "top" || part == "bottom" else { throw ControlError("part is \"top\" or \"bottom\".") }
                let top = part == "top"
                let cam = top ? st.top : st.bottom
                let render = st.panelSize(render: c.format.renderSize, top: top)
                if a.bool("reset") == true {
                    change(m, c.id) { $0.changeStackFraming(st.id) { if top { $0.top = nil } else { $0.bottom = nil } } }
                    said.append("\(part) back to the camera's own position")
                } else {
                    var f = c.stackPartFraming(st, top: top)
                    if let z = a.num("zoom") { let zr = m.zoomRange(angle: cam, render: render); f.zoom = min(zr.upperBound, max(zr.lowerBound, z)) }
                    if a.str("zoom")?.lowercased() == "fit" { f.zoom = m.fitZoom(angle: cam, render: render) }
                    let lim = m.framingLimits(angle: cam, render: render, zoom: f.zoom)
                    if let u = a.num("leftRight") { f.x = lim.x.upperBound - min(1, max(0, u)) * (lim.x.upperBound - lim.x.lowerBound) }
                    if let u = a.num("downUp") { f.y = lim.y.lowerBound + min(1, max(0, u)) * (lim.y.upperBound - lim.y.lowerBound) }
                    f.x = min(lim.x.upperBound, max(lim.x.lowerBound, f.x)); f.y = min(lim.y.upperBound, max(lim.y.lowerBound, f.y))
                    let set = f
                    change(m, c.id) { $0.changeStackFraming(st.id) { if top { $0.top = set } else { $0.bottom = set } } }
                    said.append(String(format: "%@ (%@): zoom %.2f×, centre x %.2f y %.2f", part, m.project.cameraName(cam), set.zoom, set.x, set.y))
                }
            } else if said.isEmpty {
                throw ControlError("Pass part: \"top\" | \"bottom\" with leftRight / downUp / zoom / reset, or captionHeight.")
            }
            return "Stacked \(m.project.cameraName(m.project.stackCode(id: st.id) ?? 0)) in \"\(c.title)\": " + said.joined(separator: "; ") + "."
        }),

        // Framing

        ControlCommand(id: "framing.set", label: "Adjust Framing", menu: "Clip inspector ▸ Adjust framing…", changesProject: true,
                       params: "{clip?, camera: \"A\"…, leftRight?: 0…1 (0 = Left end of the slider, 0.5 centred, 1 = Right: the picture moves right), downUp?: 0…1 (1 = picture moves up), zoom?: 1…2.5 zooms in; below 1 zooms out (down to 0.5, or further when needed to show the whole picture): the picture gets smaller than the frame and a blurred copy of the same camera fills the frame behind it; \"fit\" = the zoom where the whole camera picture just fits (e.g. a wide camera in a 9:16 clip). Zoomed out, leftRight/downUp slide the picture inside the frame. captionHeight?: 0.15…0.85 (centre of the captions while this camera is showing, fraction of the frame from the top) or \"style\" (use the caption style's height), reset?: true (centre + zoom only); shot?: recording seconds of any moment in one shot (see clip_inspect 'shots') → frames only that shot, camera not needed; with shot, reset: true puts that shot back on its camera's framing}",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            if a.has("shot") { return try frameShot(m, c, a) }
            guard let i = try cameraIndex(m.project, a.d["camera"]) else { throw ControlError("Pick one camera for framing.") }
            if CameraStack.isCode(i) { throw ControlError("That's a stacked look: frame its two cameras with stack.frame.") }
            var f = a.bool("reset") == true ? c.framing(for: i).pictureReset : c.framing(for: i)
            if let s = a.str("captionHeight"), ["style", "default", "none", "reset"].contains(s.lowercased()) { f.captionY = nil }
            else if let h = a.num("captionHeight") { f.captionY = min(0.85, max(0.15, h)) }
            if let z = a.num("zoom") { let zr = m.zoomRange(angle: i, format: c.format); f.zoom = min(zr.upperBound, max(zr.lowerBound, z)) }
            if a.str("zoom")?.lowercased() == "fit" { f.zoom = m.fitZoom(angle: i, format: c.format) }
            let lim = m.framingLimits(angle: i, format: c.format, zoom: f.zoom)
            if let u = a.num("leftRight") { f.x = lim.x.upperBound - min(1, max(0, u)) * (lim.x.upperBound - lim.x.lowerBound) }
            if let u = a.num("downUp") { f.y = lim.y.lowerBound + min(1, max(0, u)) * (lim.y.upperBound - lim.y.lowerBound) }
            f.x = min(lim.x.upperBound, max(lim.x.lowerBound, f.x)); f.y = min(lim.y.upperBound, max(lim.y.lowerBound, f.y))
            let set = f
            change(m, c.id) { clip in
                while clip.framing.count <= i { clip.framing.append(Framing()) }
                clip.framing[i] = set
            }
            var note = ""
            if a.has("leftRight") && lim.x.upperBound - lim.x.lowerBound < 0.001 { note += " No room left/right at this zoom (zoom in or out first)." }
            if a.has("downUp") && lim.y.upperBound - lim.y.lowerBound < 0.001 { note += " No room up/down at this zoom (zoom in or out first)." }
            if set.zoom < 0.999 { note += " Zoomed out: a blurred copy of the camera fills the frame behind the picture." }
            return "Camera \(angleName(i, m.project)) in \"\(c.title)\": zoom \(String(format: "%.2f", set.zoom))×, centre x \(String(format: "%.2f", set.x)) y \(String(format: "%.2f", set.y)), captions \(set.captionY.map { String(format: "at %.2f", $0) } ?? "at the caption style's height")." + note
        }),
        ControlCommand(id: "framing.copyToAll", label: "Copy Framing to All Clips of This Shape", menu: "Adjust framing… ▸ More", changesProject: true,
                       params: "{clip?}",
                       enabled: { hasClips($0) },
                       run: { app, a in
            let m = try model(app)
            let c = try targetClip(m, a)
            let n = m.project.clips.filter { $0.id != c.id && $0.format == c.format }.count
            m.edit(rebuild: false) { p in
                for k in p.clips.indices where p.clips[k].id != c.id && p.clips[k].format == c.format { p.clips[k].framing = c.framing }
            }
            return "Copied the framing to \(n) other \(c.format.label) clip\(n == 1 ? "" : "s")."
        }),

        // Speakers

        ControlCommand(id: "speaker.rename", label: "Rename Speaker", menu: "Speakers & Sync", changesProject: true,
                       params: "{speaker: number (1 = first) or current name, name}",
                       enabled: { !($0.claude?.project.speakers.isEmpty ?? true) },
                       run: { app, a in
            let m = try model(app)
            let i = try speakerIndex(m.project, a.d["speaker"])
            guard let n = a.str("name")?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty else { throw ControlError("Pass {\"name\": \"…\"}.") }
            m.edit(rebuild: false) { $0.speakers[i].name = n }
            m.transcriptVersion += 1
            return "Speaker \(i + 1) is now \"\(n)\"."
        }),
        ControlCommand(id: "speaker.camera", label: "Speaker's Camera", menu: "Speakers & Sync", changesProject: true,
                       params: "{speaker: number or name, camera: \"A\"…} (the camera automatic switching cuts to when this person talks)",
                       enabled: { !($0.claude?.project.speakers.isEmpty ?? true) },
                       run: { app, a in
            let m = try model(app)
            let i = try speakerIndex(m.project, a.d["speaker"])
            guard let cam = try cameraIndex(m.project, a.d["camera"]) else { throw ControlError("Pick one camera, not auto.") }
            if CameraStack.isCode(cam) { throw ControlError("A speaker's camera has to be one real camera, not a stacked look.") }
            m.edit { $0.speakers[i].angle = cam; $0.speakerCamerasByHand = true }
            return "\(m.project.speakers[i].name) → camera \(angleName(cam, m.project))."
        }),
    ]
}
