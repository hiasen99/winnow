import Foundation
import ImageIO
import CoreGraphics
import AVFoundation
import QuartzCore
import AppKit
import CoreText

/// Headless end-to-end check:  Clips2 --selftest <outdir> <cameraA> <cameraB>
@MainActor
enum SelfTest {
    static func log(_ s: String) { print(s); fflush(stdout) }

    /// Clips2 --synctest <project folder>: pairwise sync report from the cached envelopes.
    static func syncReport(folder: URL) -> Int32 {
        guard let p = try? Store.load(folder) else { log("can't load"); return 1 }
        let envs = p.angles.indices.map { Store.loadEnvelope(folder: folder, angle: $0) }
        for (i, a) in p.angles.enumerated() { log("[\(i)] \(a.name) \(a.isVideo ? "video" : "audio") dur \(Int(a.duration)) env \(envs[i]?.count ?? 0) current offset \(String(format: "%.3f", a.offset))") }
        for i in p.angles.indices { for j in p.angles.indices where j > i {
            if let a = envs[i], let b = envs[j], let c = AudioAnalysis.coarse(a, b) {
                let d = AudioAnalysis.drift(a, b, offset: c.offset)
                log(String(format: "pair %d-%d  rel %+.2f s  conf %.2f  drift %.2f s", i, j, c.offset, c.confidence, d))
            }
        }}
        let root = p.videoIndices.first { envs[$0] != nil } ?? 0
        let plan = AudioAnalysis.solve(envelopes: envs, root: root)
        for i in p.angles.indices {
            log("plan [\(i)] offset \(plan.offsets[i].map { String(format: "%.3f", $0) } ?? "—") via \(plan.partner[i].map(String.init) ?? "-") conf \(plan.confidence[i].map { String(format: "%.2f", $0) } ?? "-")")
        }
        return 0
    }

    /// Clips2 --resynctest <project folder COPY>: runs Re-sync on it and prints the result.
    static func resyncTest(folder: URL) async -> Int32 {
        do {
            let m = try ProjectModel(folder: folder)
            await m.open()
            let t0 = Date()
            await m.resync()
            if let e = m.errorText { log("ERROR: \(e)"); return 1 }
            log("resync took \(String(format: "%.1f", Date().timeIntervalSince(t0)))s")
            for a in m.project.angles {
                log("\(a.name): offset \(String(format: "%.3f", a.offset)) with \(a.syncedWith ?? "(reference)") score \(a.syncScore.map { String(format: "%.1f", $0) } ?? "-") drift \(a.syncDrift.map { String(format: "%.3f", $0) } ?? "-") failed \(a.syncFailed)")
            }
            log("notice: \(m.notice ?? "")")
            log("words \(m.project.words.count) speakers \(m.project.speakers.map { "\($0.name)->\(m.project.angles[$0.angle].name)" })")
            var line = "", spk = -1, lines = 0
            for w in m.project.words {
                if w.speaker != spk {
                    if !line.isEmpty { log(String(line.prefix(140))); lines += 1; if lines > 14 { break } }
                    spk = w.speaker; line = "[S\(spk + 1) \(fmtTime(w.start))] "
                }
                line += w.text + " "
            }
            return 0
        } catch { log("FAILED \(error)"); return 1 }
    }

    static func run(files: [URL]) async -> Int32 {
        guard files.count >= 2 else { log("usage: --selftest outdir files…"); return 2 }
        let outDir = files[0]
        let all = Array(files.dropFirst())
        let plusAt = all.firstIndex { $0.lastPathComponent == "+" }
        let media = plusAt.map { Array(all[..<$0]) } ?? all
        let later = plusAt.map { Array(all[($0 + 1)...]) } ?? []
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        do {
            let t0 = Date()
            let folder = try Store.create(name: "selftest", files: media)
            let m = try ProjectModel(folder: folder)
            await m.open()
            if let e = m.errorText { log("ERROR: \(e)"); return 1 }
            if !later.isEmpty {
                log("before adding: speakers \(m.project.speakers.count), words \(m.project.words.count)")
                // a clip made before adding, to check it survives
                _ = m.addIdeas([ClipIdea(title: "early", start: 12, end: 19)])
                await m.addFiles(later)
                if let e = m.errorText { log("ERROR adding: \(e)"); return 1 }
                log("after adding: \(m.notice ?? "")")
                log("early clip audio: \(m.project.clips[0].audio.on)  ranges \(m.project.clips[0].ranges)")
            }
            let p = m.project
            log("analysis took \(String(format: "%.1f", Date().timeIntervalSince(t0)))s")
            for a in p.angles {
                log("source \(a.name) video=\(a.isVideo): dur \(String(format: "%.2f", a.duration)) offset \(String(format: "%.4f", a.offset)) size \(Int(a.width))x\(Int(a.height)) fps \(a.fps) audio \(a.hasAudio) gain \(String(format: "%.1f", a.gainDB))")
            }
            log("sync confidence: \(p.syncConfidence.map { String(format: "%.2f", $0) } ?? "-")")
            log("words: \(p.words.count), speakers: \(p.speakers.count)")
            var line = "", spk = -1
            for w in p.words {
                if w.speaker != spk { if !line.isEmpty { log(line) }; spk = w.speaker; line = "[S\(spk + 1) \(String(format: "%.2f", w.start))] " }
                line += w.text + " "
            }
            log(line)
            log("auto schedule:")
            for s in m.auto { log(String(format: "  %.2f–%.2f  angle %d", s.start, s.end, s.angle)) }

            // a clip with a removed word, a manual cut, captions, 9:16
            guard p.words.count > 20 else { log("too few words"); return 1 }
            let ideas = ClipFinder.parse("""
            {"clips":[{"title":"Selftest clip","start":\(p.words[0].start),"end":\(p.words[min(p.words.count - 1, 45)].end),"why":"test","score":7}]}
            """)
            log("parsed ideas: \(ideas.count)")
            let added = m.addIdeas(ideas)
            log("added clips: \(added)")
            m.selection = 3...4
            m.cutSelection()
            // a sound change partway through: Mic/source 2 only for words 10..20
            if m.project.angles.filter({ $0.hasAudio }).count > 1 {
                m.selection = 10...20
                m.audioPreset(m.project.speechIndices.last ?? 1)
                m.selection = nil
                let sc = m.selectedClip!
                log("sound segments: " + sc.soundSegments().map { String(format: "%.2f–%.2f ", $0.start, $0.end) + soundLabel(m.project, $0.on) }.joined(separator: " | "))
            }
            let c = m.selectedClip!
            log("clip ranges: \(c.ranges.map { String(format: "%.2f–%.2f", $0.start, $0.end) })  output \(String(format: "%.2f", c.outputDuration))s")
            let pieces = Schedule.pieces(project: m.project, clip: c, auto: m.auto)
            for pc in pieces { log(String(format: "  piece out %.2f  master %.2f  dur %.2f  angle %d", pc.outStart, pc.masterStart, pc.duration, pc.angle)) }
            log("player duration: \(String(format: "%.2f", m.engine.duration))")

            let lines = ClipFinder.parseLines("0:05 - 0:20 First idea\n1:02.5 – 1:30 Second one")
            log("timestamp lines parsed: \(lines.map { "\($0.start)-\($0.end) \($0.title)" })")
            for idea in ClipFinder.parseLines("0:12 - 0:19 a\n0:28.4 - 0:32.3 b\n0:20 - 0:27 c") {
                let (a, b) = ClipFinder.snap(idea, words: m.project.words)
                let ws = m.project.words.filter { $0.start >= a && $0.end <= b }
                log(String(format: "snap %.1f-%.1f -> %.2f-%.2f  ", idea.start, idea.end, a, b) + "\(ws.first?.text ?? "") … \(ws.last?.text ?? "")")
            }
            let prompt = ClipFinder.prompt(m.project, count: 3, minLen: 10, maxLen: 40, guidance: "")
            try prompt.write(to: outDir.appendingPathComponent("prompt.txt"), atomically: true, encoding: .utf8)

            let url = outDir.appendingPathComponent("selftest-clip.mp4")
            let t1 = Date()
            try await Exporter.export(project: m.project, clip: c, auto: m.auto, loaded: m.loaded, to: url) { _ in }
            log("export took \(String(format: "%.1f", Date().timeIntervalSince(t1)))s -> \(url.path)")
            var bs = m.project.captionStyle; bs.wordBox = true; bs.wordBoxColor = RGBA(r: 1, g: 0.83, b: 0); bs.activeColor = .black; bs.mode = .highlight
            m.setCaptionStyle(bs)
            var h = c; h.format = .horizontal; h.captions = true; h.switches = [AngleSwitch(time: c.start + 4, angle: 1)]
            try await Exporter.export(project: m.project, clip: h, auto: m.auto, loaded: m.loaded,
                                      to: outDir.appendingPathComponent("selftest-169.mp4")) { _ in }
            log("exported 16:9 version")
            // zoomed out below 1×: whole picture in a 9:16 frame with a blurred copy behind (Core Image compositor)
            do {
                var z = c; z.format = .vertical; z.captions = true
                let fit = m.fitZoom(angle: 0, format: .vertical)
                z.framing = m.project.angles.indices.map { _ in Framing(x: 0.5, y: 0.5, zoom: fit) }
                let zb = try CompositionBuilder.build(project: m.project, clip: z, auto: m.auto, loaded: m.sources, format: .vertical)
                log(String(format: "zoomed out: fit %.3f, range %.3f-%.1f, compositor %@, %d instructions", fit,
                           m.zoomRange(angle: 0, format: .vertical).lowerBound, m.zoomRange(angle: 0, format: .vertical).upperBound,
                           zb.videoComposition.customVideoCompositorClass == nil ? "built-in" : "blur", zb.videoComposition.instructions.count))
                func probe(_ img: CGImage) -> String {
                    let w = img.width, h = img.height
                    var px = [UInt8](repeating: 0, count: w * h * 4)
                    let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
                    func lum(_ x: Int, _ y: Int) -> Int { let k = (y * w + x) * 4; return (Int(px[k]) + Int(px[k + 1]) + Int(px[k + 2])) / 3 }
                    return "\(w)x\(h) top \(lum(w / 2, 4)) centre \(lum(w / 2, h / 2)) bottom \(lum(w / 2, h - 5))"
                }
                for cap in [false, true] {
                    let img = try await Exporter.frame(project: m.project, clip: z, auto: m.auto, loaded: m.sources, at: 1.0, captions: cap, maxSide: 960)
                    log("zoomed-out frame (captions \(cap)): " + probe(img))
                    if let dest = CGImageDestinationCreateWithURL(outDir.appendingPathComponent("zoomout-\(cap ? "cap" : "plain").png") as CFURL, "public.png" as CFString, 1, nil) {
                        CGImageDestinationAddImage(dest, img, nil); CGImageDestinationFinalize(dest)
                    }
                }
                var z2 = z; z2.framing = m.project.angles.indices.map { _ in Framing(x: 0.5, y: 0.2, zoom: 0.6) }
                let img2 = try await Exporter.frame(project: m.project, clip: z2, auto: m.auto, loaded: m.sources, at: 1.0, captions: false, maxSide: 960)
                log("zoomed-out 0.6 moved up: " + probe(img2))
                if let dest = CGImageDestinationCreateWithURL(outDir.appendingPathComponent("zoomout-06.png") as CFURL, "public.png" as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, img2, nil); CGImageDestinationFinalize(dest)
                }
                let t2 = Date()
                try await Exporter.export(project: m.project, clip: z, auto: m.auto, loaded: m.loaded,
                                          to: outDir.appendingPathComponent("selftest-zoomout.mp4")) { _ in }
                log(String(format: "exported zoomed-out 9:16 with captions in %.1fs", Date().timeIntervalSince(t2)))
                let lim = m.framingLimits(angle: 0, format: .vertical, zoom: 0.6)
                log(String(format: "framing limits 9:16 zoom 0.6: x %.3f-%.3f y %.3f-%.3f", lim.x.lowerBound, lim.x.upperBound, lim.y.lowerBound, lim.y.upperBound))
            }
            // stacked look: two cameras at once, one above the other
            do {
                var problems: [String] = []
                func lums(_ img: CGImage) -> (w: Int, h: Int, px: [UInt8]) {
                    let w = img.width, h = img.height
                    var px = [UInt8](repeating: 0, count: w * h * 4)
                    let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
                    return (w, h, px)
                }
                func lum(_ f: (w: Int, h: Int, px: [UInt8]), _ x: Int, _ y: Int) -> Double {
                    let k = (y * f.w + x) * 4; return Double(Int(f.px[k]) + Int(f.px[k + 1]) + Int(f.px[k + 2])) / 3
                }
                /// mean |difference| between two same-size regions (rows y0..<y0+n of a, rows y1..<y1+n of b)
                func diff(_ a: (w: Int, h: Int, px: [UInt8]), _ y0: Int, _ b: (w: Int, h: Int, px: [UInt8]), _ y1: Int, _ n: Int) -> Double {
                    var s = 0.0, k = 0
                    for y in stride(from: 4, to: n - 4, by: 7) { for x in stride(from: 4, to: a.w - 4, by: 7) { s += abs(lum(a, x, y0 + y) - lum(b, x, y1 + y)); k += 1 } }
                    return s / Double(max(1, k))
                }
                guard let code = m.addStack(), let sid = m.project.stack(code: code)?.id else { throw ClipsError("no stacked look made") }
                if Control.angleName(code, m.project) != "A/B" { problems.append("name \(Control.angleName(code, m.project))") }
                if (try? Control.cameraIndex(m.project, "A/B")) != code || (try? Control.cameraIndex(m.project, "stack 1")) != code { problems.append("MCP names") }
                var st = c; st.format = .vertical; st.captions = true
                st.switches = [AngleSwitch(time: st.start + 1, angle: code)]
                let pcs = Schedule.pieces(project: m.project, clip: st, auto: m.auto)
                let sb = try CompositionBuilder.build(project: m.project, clip: st, auto: m.auto, loaded: m.sources, format: .vertical)
                let nPanels = sb.videoComposition.instructions.compactMap { ($0 as? FramedInstruction)?.panels.count }.max() ?? 0
                if nPanels != 2 { problems.append("panels \(nPanels)") }
                if sb.videoComposition.customVideoCompositorClass == nil { problems.append("built-in compositor") }
                guard let spc = pcs.first(where: { CameraStack.isCode($0.angle) }) else { throw ClipsError("no stacked shot: \(pcs.map { $0.angle })") }
                let tOut = spc.outStart + spc.duration / 2
                log(String(format: "stack shots: %@ (frame at %.2f)", pcs.map { String(format: "%d %.2f+%.2f", $0.angle, $0.outStart, $0.duration) }.joined(separator: ", "), tOut))
                let i1 = try await Exporter.frame(project: m.project, clip: st, auto: m.auto, loaded: m.sources, at: tOut, captions: false, maxSide: 1920)
                try Stills.write(i1, to: outDir.appendingPathComponent("stack-ab.png"), format: .png)
                let f1 = lums(i1)
                let half = f1.h / 2
                let topVsBottom = diff(f1, 0, f1, half, half)
                // swapped (B over A): with the seam halfway both parts are the same size, so the new top is the old bottom
                m.swapStack(sid)
                let i2 = try await Exporter.frame(project: m.project, clip: st, auto: m.auto, loaded: m.sources, at: tOut, captions: false, maxSide: 1920)
                try Stills.write(i2, to: outDir.appendingPathComponent("stack-ba.png"), format: .png)
                let f2 = lums(i2)
                let swapTop = diff(f2, 0, f1, half, half), swapBottom = diff(f2, half, f1, 0, half)
                if !(swapTop < 4 && swapBottom < 4 && topVsBottom > swapTop + 4) { problems.append("swap") }
                if Control.angleName(code, m.project) != "B/A" { problems.append("swapped name") }
                m.swapStack(sid)
                // a thick white line on the seam
                m.changeStack(sid) { $0.line = 0.012; $0.lineColor = .white }
                let i3 = try await Exporter.frame(project: m.project, clip: st, auto: m.auto, loaded: m.sources, at: tOut, captions: false, maxSide: 1920)
                let f3 = lums(i3)
                let seamLum = lum(f3, f3.w / 2, f3.h / 2)
                if seamLum < 230 { problems.append(String(format: "line %.0f", seamLum)) }
                // framing one part moves only that part
                var fr = st; fr.changeStackFraming(sid) { $0.top = Framing(x: 0.5, y: 0.5, zoom: 1.6) }
                let i4 = try await Exporter.frame(project: m.project, clip: fr, auto: m.auto, loaded: m.sources, at: tOut, captions: false, maxSide: 1920)
                try Stills.write(i4, to: outDir.appendingPathComponent("stack-topzoom.png"), format: .png)
                let f4 = lums(i4)
                let zTop = diff(f4, 0, f3, 0, half - 40), zBottom = diff(f4, half + 40, f3, half + 40, half - 40)
                if !(zTop > 4 && zBottom < 2) { problems.append(String(format: "part framing %.1f/%.1f", zTop, zBottom)) }
                // captions sit on the seam while the look shows
                let tr = Captions.track(for: st, project: m.project, renderSize: ClipFormat.vertical.renderSize)
                let onSeam = tr.pages.filter { pg in pcs.contains { CameraStack.isCode($0.angle) && pg.start >= $0.outStart - 0.01 && pg.end <= $0.outStart + $0.duration + 0.01 } }
                if onSeam.isEmpty || onSeam.contains(where: { abs(($0.positionY ?? -1) - 0.5) > 0.001 }) { problems.append("captions \(onSeam.map { $0.positionY ?? -1 })") }
                // export with the custom compositor and two camera tracks
                let t3 = Date()
                var ex = st; ex.ranges = [TimeRange(start: st.start, end: min(st.end, st.start + 4))]
                try await Exporter.export(project: m.project, clip: ex, auto: m.auto, loaded: m.loaded,
                                          to: outDir.appendingPathComponent("selftest-stack.mp4")) { _ in }
                let exported = Date().timeIntervalSince(t3)
                // saved and loaded again
                m.saveNow()
                let re = try Store.load(m.folder)
                if re.stacks?.count != 1 || re.stacks?.first?.lineThickness != 0.012 { problems.append("reload") }
                // removing it sends clips that used it back to automatic
                let k = m.project.clips.indices.first!
                m.edit(rebuild: false) { $0.clips[k].switches = [AngleSwitch(time: $0.clips[k].start + 0.5, angle: code)] }
                m.removeStack(sid)
                if !m.project.clips[k].switches.isEmpty || m.project.stacks != nil { problems.append("remove") }
                m.edit(rebuild: false) { $0.clips[k].switches = [] }
                log(String(format: "stack: %d shots, %d panels, top/bottom differ %.1f, swapped %.1f/%.1f, seam line %.0f, part zoom %.1f/%.1f, %d captions on the seam, export %.1fs — ",
                           pcs.count, nPanels, topVsBottom, swapTop, swapBottom, seamLum, zTop, zBottom, onSeam.count, exported)
                    + (problems.isEmpty ? "ok" : "FAILED " + problems.joined(separator: "; ")))
            } catch { log("stack test FAILED: \(error)") }
            try await Exporter.exportAudio(project: m.project, clip: c, auto: m.auto, loaded: m.loaded,
                                           to: outDir.appendingPathComponent("selftest-audio.m4a"), wav: false) { _ in }
            try await Exporter.exportAudio(project: m.project, clip: c, auto: m.auto, loaded: m.loaded,
                                           to: outDir.appendingPathComponent("selftest-audio.wav"), wav: true) { _ in }
            log("exported audio m4a + wav")
            // timeline selection cut + pause shortening
            let d0 = m.selectedClip!.outputDuration
            m.tlSel = 1.0...1.5
            m.cutTimelineSelection()
            let d1 = m.selectedClip!.outputDuration
            m.shortenPauses(over: 0.4, keep: 0.15)
            let d2 = m.selectedClip!.outputDuration
            log(String(format: "timeline cut: %.2f -> %.2f (−0.5 expected), pauses: -> %.2f  [%@]", d0, d1, d2, m.notice ?? ""))
            // --- new editing features ---
            do {
                let cc = m.selectedClip!
                let segs = cc.segments
                log("segments: \(segs.count) ranges: \(cc.ranges.count)")
                // drag the end of the first block 0.3 s later (into the cut) and the start of the last block 0.2 s later
                let ext = m.trimmed(cc, segments: segs, edge: TrimEdge(segment: 0, side: .end), to: segs[0].master.end + 0.3)
                log(String(format: "trim first block end +0.3: %.2f -> %.2f", cc.outputDuration, ext.outputDuration))
                let shr = m.trimmed(cc, segments: segs, edge: TrimEdge(segment: segs.count - 1, side: .start), to: segs[segs.count - 1].master.start + 0.2)
                log(String(format: "trim last block start +0.2: %.2f -> %.2f", cc.outputDuration, shr.outputDuration))
                // pull the clip end out past its end (extend)
                let ext2 = m.trimmed(cc, segments: segs, edge: TrimEdge(segment: segs.count - 1, side: .end), to: cc.end + 1.0)
                log(String(format: "extend clip end +1.0: %.2f -> %.2f", cc.outputDuration, ext2.outputDuration))
                // blade at 2 s, then delete the block after it
                m.engine.seek(2.0)
                m.bladeAtPlayhead()
                let bc = m.selectedClip!
                log("after blade: segments \(bc.segments.count) splits \(bc.splits ?? [])")
                let d3 = bc.outputDuration
                m.selectSegment(atOutput: 2.5)
                let blk = m.tlSel
                m.cutTimelineSelection()
                log(String(format: "deleted block %@: %.2f -> %.2f", blk.map { String(format: "%.2f-%.2f", $0.lowerBound, $0.upperBound) } ?? "nil", d3, m.selectedClip!.outputDuration))
                m.undo()
                log(String(format: "undo: %.2f", m.selectedClip!.outputDuration))
                // live trim through the gesture API = one undo step
                let before = m.selectedClip!.outputDuration
                let ks = m.selectedClip!.segments
                m.beginTrim(TrimEdge(segment: ks.count - 1, side: .end), x: 100, secondsPerPixel: 0.01)
                m.updateTrim(x: 80); m.updateTrim(x: 60); m.updateTrim(x: 50)
                m.endTrim()
                let after = m.selectedClip!.outputDuration
                m.undo()
                log(String(format: "gesture trim: %.2f -> %.2f, one undo -> %.2f", before, after, m.selectedClip!.outputDuration))
                // transcript fixes
                let w5 = m.project.words[5].text
                let n5 = m.occurrences(of: 5...5).count
                m.correctWords(5...5, to: "FIXED", everywhere: false)
                log("fix one word: '\(w5)' -> '\(m.project.words[5].text)' (heard \(n5)x)")
                m.undo()
                let wc = m.project.words.count
                m.correctWords(7...7, to: "two words", everywhere: false)
                log("split word: count \(wc) -> \(m.project.words.count), '\(m.project.words[7].text)' '\(m.project.words[8].text)' \(String(format: "%.2f-%.2f %.2f-%.2f", m.project.words[7].start, m.project.words[7].end, m.project.words[8].start, m.project.words[8].end))")
                m.undo()
                let the = m.project.words.firstIndex { ProjectModel.norm($0.text) == "the" } ?? 0
                let nThe = m.occurrences(of: the...the).count
                m.correctWords(the...the, to: "THEE", everywhere: true)
                log("replace everywhere: \(nThe) places, now \(m.project.words.filter { ProjectModel.norm($0.text) == "thee" }.count) THEE; notice \(m.notice ?? "")")
                m.undo()
                // hiding words: the clip keeps its length, captions lose the word, survives a save / load
                let hc = m.selectedClip!
                let capBefore = Captions.words(for: hc, project: m.project, uppercase: false).count
                let hi = m.project.words.firstIndex { hc.outputTime(forMaster: ($0.start + $0.end) / 2) != nil } ?? 0
                m.setHidden(hi...hi, true)
                let capAfter = Captions.words(for: m.selectedClip!, project: m.project, uppercase: false).count
                let hback = try Store.decoder.decode(Project.self, from: Store.encoder.encode(m.project))
                log(String(format: "hide word '%@': captions %d -> %d, clip %.2f -> %.2f, hidden after reload %@, finder text has it %@",
                           m.project.words[hi].text, capBefore, capAfter, hc.outputDuration, m.selectedClip!.outputDuration,
                           hback.words[hi].isHidden ? "yes" : "no",
                           ClipFinder.transcriptLines(m.project).contains(m.project.words[hi].text) ? "maybe (same word elsewhere)" : "no"))
                m.setHidden(hi...hi, false)
                log("unhide: hidden count \(m.hiddenWordCount), captions \(Captions.words(for: m.selectedClip!, project: m.project, uppercase: false).count)")
                m.undo(); m.undo()
                let theH = m.project.words.firstIndex { ProjectModel.norm($0.text) == "the" } ?? 0
                m.setHidden(theH...theH, true, everywhere: true)
                log("hide everywhere: \(m.hiddenWordCount) hidden, \(m.project.words.count) words kept; notice \(m.notice ?? "")")
                m.undo()
                log("after undo: \(m.hiddenWordCount) hidden")
                // review marks + markers survive a save / load
                m.toggleStatus(.used)
                m.addMarker()
                let data = try Store.encoder.encode(m.project)
                let back = try Store.decoder.decode(Project.self, from: data)
                log("status after reload: \(back.clips.first { $0.id == m.selectedClipID }?.status?.rawValue ?? "nil"), markers \(back.markers?.count ?? 0)")
                // an old project file (no new keys) still loads
                var obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                obj["markers"] = nil
                if var cl = obj["clips"] as? [[String: Any]] { for k in cl.indices { cl[k]["status"] = nil; cl[k]["splits"] = nil }; obj["clips"] = cl }
                let old = try Store.decoder.decode(Project.self, from: JSONSerialization.data(withJSONObject: obj))
                log("old-format project loads: \(old.clips.count) clips")
                m.toggleStatus(.used)
                let lim = m.framingLimits(angle: 0, format: .vertical, zoom: 1)
                log(String(format: "framing limits 9:16 zoom 1: x %.3f-%.3f y %.3f-%.3f", lim.x.lowerBound, lim.x.upperBound, lim.y.lowerBound, lim.y.upperBound))
                // --- captions edited by hand ---
                do {
                    func capLine(_ tag: String) {
                        let its = m.captionItems
                        let ids = Set(its.map { $0.id })
                        log("\(tag): \(its.count) captions (unique ids \(ids.count == its.count ? "yes" : "NO")), hand \(its.filter { $0.isHand }.count), blocks \(m.selectedClip?.captionBlocks?.count ?? 0)")
                    }
                    capLine("captions auto")
                    let items0 = m.captionItems
                    guard items0.count >= 2 else { throw ClipsError("selftest: need 2+ captions, got \(items0.count)") }
                    let first = items0[0]
                    // retype the first caption: becomes hand-made, the others keep their text and ids
                    m.setCaptionText(first.id, "Hello there friend")
                    let a1 = m.captionItems
                    log("retype: '\(a1.first { $0.id == first.id }?.text ?? "?")', second same id+text \(a1.count > 1 && a1[1].id == items0[1].id && a1[1].text == items0[1].text ? "yes" : "no")")
                    capLine("after retype")
                    // the preview + .srt use it
                    let srt1 = Captions.srt(Captions.track(for: m.selectedClip!, project: m.project))
                    log("srt has new text: \(srt1.contains("Hello there friend") ? "yes" : "no")")
                    // split it at its middle, join it back
                    let it1 = m.captionItems.first { $0.id == first.id }!
                    m.splitCaption(first.id, atOutput: (it1.start + it1.end) / 2)
                    capLine("after split")
                    m.joinCaptionWithNext(first.id)
                    capLine("after join")
                    log("joined text: '\(m.captionItems.first { $0.id == first.id }?.text ?? "?")'")
                    // move the second caption later by 0.2 s with a drag (one undo step); its words don't get an extra caption
                    let second = m.captionItems[1]
                    let n0 = m.captionItems.count
                    let wasSnapping = m.snapping; m.snapping = false
                    m.beginCaptionDrag(second.id, mode: .move, atOutput: second.start + 0.05)
                    m.updateCaptionDrag(toOutput: second.start + 0.15, spp: 0.01)
                    m.updateCaptionDrag(toOutput: second.start + 0.25, spp: 0.01)
                    m.endCaptionDrag()
                    let moved = m.captionItems.first { $0.id == second.id }
                    log(String(format: "move: %.2f -> %.2f (+0.2 expected unless blocked by the next caption), captions %d -> %d", second.start, moved?.start ?? -1, n0, m.captionItems.count))
                    // drag its end edge 0.3 s earlier
                    let mv = m.captionItems.first { $0.id == second.id }!
                    m.beginCaptionDrag(second.id, mode: .end, atOutput: mv.end)
                    m.updateCaptionDrag(toOutput: mv.end - 0.3, spp: 0.01)
                    m.endCaptionDrag()
                    let tr = m.captionItems.first { $0.id == second.id }!
                    log(String(format: "trim end: %.2f -> %.2f", mv.end, tr.end))
                    m.undo()
                    log(String(format: "undo trim: end %.2f", m.captionItems.first { $0.id == second.id }?.end ?? -1))
                    m.snapping = wasSnapping
                    // delete a caption: it stays as an empty "no caption" block, the transcript doesn't fill it back in
                    m.deleteCaption(second.id)
                    let del = m.captionItems.first { $0.id == second.id }
                    let srt2 = Captions.srt(Captions.track(for: m.selectedClip!, project: m.project))
                    log("delete: text '\(del?.text ?? "gone")', srt entries \(srt2.components(separatedBy: " --> ").count - 1) of \(m.captionItems.count) captions")
                    // make the clip longer: the new words get automatic captions
                    let before = m.captionItems.count
                    let segsL = m.selectedClip!.segments
                    let longer = m.trimmed(m.selectedClip!, segments: segsL, edge: TrimEdge(segment: segsL.count - 1, side: .end), to: m.selectedClip!.end + 3)
                    m.updateClip { $0 = longer }
                    capLine("clip 3 s longer (was \(before))")
                    // survives save / load
                    let back = try Store.decoder.decode(Project.self, from: Store.encoder.encode(m.project))
                    log("caption blocks after reload: \(back.clips.first { $0.id == m.selectedClipID }?.captionBlocks?.count ?? 0)")
                    // reset to automatic, then undo brings the edits back
                    m.resetCaptions()
                    capLine("reset")
                    m.undo()
                    capLine("undo reset")
                    // export with hand-made captions
                    let lay = Captions.makeLayer(Captions.track(for: m.selectedClip!, project: m.project), style: m.project.captionStyle,
                                                 renderSize: m.selectedClip!.format.renderSize, total: m.selectedClip!.outputDuration)
                    log("caption layer pages: \(lay.sublayers?.count ?? 0)")
                    // the spoken-word box glides on a spring: 100 pt wide box at x 0…100 → 60 pt box at x 200…260
                    let kfm = WordBoxMotion.keyframes([(time: 1, rect: CGRect(x: 0, y: 0, width: 100, height: 50)),
                                                       (time: 2, rect: CGRect(x: 200, y: 0, width: 60, height: 50))], end: 3)
                    let moveKF = zip(kfm.times, kfm.rects).filter { $0.0 >= 2 }
                    let peakX = moveKF.map { Double($0.1.midX) }.max() ?? 0
                    let appear = kfm.rects.first.map { Double($0.width) } ?? 0
                    log(String(format: "word box glide: %d key frames, appears at %.0f%% size, overshoot %.1f%%, settles in %.0f ms",
                               kfm.times.count, appear, (peakX - 230) / 180 * 100, ((moveKF.last?.0 ?? 2) - 2) * 1000))
                    // Tighten: a plan on the test clip (dry run) and the filler / repeat rules
                    do {
                        let tc = m.selectedClip!
                        let plan = m.tightenPlan(tc, TightenSettings())
                        let fake = [Word(text: "So", start: 0, end: 0.3), Word(text: "um,", start: 0.5, end: 0.8), Word(text: "I", start: 1.0, end: 1.1),
                                    Word(text: "I", start: 1.2, end: 1.3), Word(text: "think", start: 1.4, end: 1.7), Word(text: "and-", start: 1.8, end: 2.0),
                                    Word(text: "yes.", start: 3.6, end: 3.9)]
                        var fc = tc; fc.ranges = [TimeRange(start: 0, end: 4)]
                        let fp = Tighten.plan(clip: fc, words: fake, settings: TightenSettings(), level: nil)
                        log("tighten: test clip \(plan.count) cuts (\(String(format: "%.2f", plan.reduce(0) { $0 + $1.length })) s); rules → " +
                            fp.map { "\($0.kind.rawValue):\($0.text)" }.joined(separator: ", "))
                    }
                    // Descript look: balanced lines, sentence ends, box pop, and a caption layer that builds
                    do {
                        let bal = DescriptCaptions.balance([100, 300, 100, 100, 300], gap: 20, maxW: 520).map { $0.count }
                        let ends = ["SAID.", "HERE?\"", "SERMON.\"", "QUOTE...", "SO"].map { DescriptCaptions.endsSentence($0) }
                        var ds = m.project.captionStyle; ds.descript = true; ds.wordBox = true; ds.fontName = "RobotoCondensed-Bold"
                        let dl = DescriptCaptions.makeLayer(Captions.track(for: m.selectedClip!, project: m.project), style: ds,
                                                            renderSize: m.selectedClip!.format.renderSize, total: m.selectedClip!.outputDuration)
                        log(String(format: "descript captions: lines %@, sentence ends %@, pop %.2f/%.2f/%.2f, %d pages, font %@",
                                   bal.map(String.init).joined(separator: "+"), ends.map { $0 ? "y" : "n" }.joined(),
                                   DescriptCaptions.popScale(0), DescriptCaptions.popScale(0.09), DescriptCaptions.popScale(0.3),
                                   dl.sublayers?.count ?? 0, NSFont(name: "RobotoCondensed-Bold", size: 10) != nil ? "ok" : "MISSING"))
                    }
                    // follow a point: a made-up track of a camera drifting and zooming; the point must stay put in a 9:16 frame
                    do {
                        var tr = FollowTrack(angle: 0, start: 0, end: 4)
                        var run = FollowRun(pick: FollowPick(time: 0.5, rect: CGRect(x: 0.55, y: 0.45, width: 0.1, height: 0.1)), samples: [])
                        for i in 0...120 {
                            let t = Double(i) / 30, z = 1 + 0.1 * t
                            run.samples.append(FollowSample(t: t, x: 0.5 + (0.1 + 0.03 * sin(t * 2)) * z, y: 0.5 + 0.02 * cos(t * 3), s: 0.1 * z))
                        }
                        tr.runs = [run]; tr.lockSize = true; tr.smoothing = 0
                        let src = CGSize(width: 1920, height: 1080), rnd = ClipFormat.vertical.renderSize
                        let p = Follow.path(tr, base: Framing(x: 0.5, y: 0.5, zoom: 1), from: 0, to: 4, source: src, render: rnd,
                                            zoomRange: CompositionBuilder.minZoom(source: src, render: rnd)...CompositionBuilder.maxZoom)
                        var outs: [CGPoint] = [], sizes: [Double] = []
                        for f in p.frames {
                            let pp = CompositionBuilder.placementParts(natural: src, render: rnd, framing: f.framing)
                            outs.append(CGPoint(x: f.feature.x * src.width * pp.s + pp.tx, y: f.feature.y * src.height * pp.s + pp.ty))
                            sizes.append(f.size * Double(pp.s))
                        }
                        let moved = outs.map { hypot($0.x - outs[0].x, $0.y - outs[0].y) }.max() ?? 0
                        let grew = (sizes.max() ?? 0) / max(1e-9, sizes.min() ?? 1)
                        log(String(format: "follow: %d frames, extra zoom %.2f, point moves %.2f px, size varies %.1f%%, edges %d",
                                   p.frames.count, p.boost, moved, (grew - 1) * 100, p.edges.count))
                        // only when it leaves: sways inside the frame (no move), goes well out to the side (drifts over), comes back (drifts home)
                        var lt = FollowTrack(angle: 0, start: 0, end: 14)
                        var lr = FollowRun(pick: FollowPick(time: 0, rect: CGRect(x: 0.48, y: 0.38, width: 0.04, height: 0.07)), samples: [])
                        for i in 0...420 {
                            let t = Double(i) / 30, go = min(1, max(0, (t - 4) / 0.8)) - min(1, max(0, (t - 9) / 0.8))
                            lr.samples.append(FollowSample(t: t, x: 0.5 + 0.04 * sin(t * 3) + 0.25 * go, y: 0.415, s: 0.053))
                        }
                        lt.runs = [lr]; lt.onlyWhenLeaving = true
                        let lp = Follow.path(lt, base: Framing(x: 0.5, y: 0.5, zoom: 1), from: 0, to: 14, source: src, render: rnd,
                                             zoomRange: CompositionBuilder.minZoom(source: src, render: rnd)...CompositionBuilder.maxZoom)
                        let early = lp.frames.filter { $0.t < 2.8 }.map { abs($0.framing.x - 0.5) }.max() ?? 9
                        let endX = lp.at(7)?.framing.x ?? 0, homeX = lp.frames.last?.framing.x ?? 0
                        let leaveOK = early < 1e-9 && abs(endX - 0.75) < 0.08 && abs(homeX - 0.5) < 1e-6
                        log(String(format: "follow only when leaving: moved %.4f while inside, away at %.3f (want about 0.75), back at %.3f (want 0.5) %@", early, endX, homeX, leaveOK ? "ok" : "WRONG"))
                        if !leaveOK { throw ControlError("follow only when leaving") }
                    }
                    // a camera with its own caption height
                    let ang = m.project.videoIndices.first ?? 0
                    m.updateClip { c in
                        while c.framing.count <= ang { c.framing.append(Framing()) }
                        c.framing[ang].captionY = 0.3
                    }
                    let trc = Captions.track(for: m.selectedClip!, project: m.project)
                    let pcs = Schedule.pieces(project: m.project, clip: m.selectedClip!, auto: m.auto)
                    log("camera caption height: \(trc.pages.filter { $0.positionY == 0.3 }.count) of \(trc.pages.count) captions at 0.3; cameras \(Set(pcs.map { $0.angle }).sorted())")
                    let back2 = try Store.decoder.decode(Project.self, from: Store.encoder.encode(m.project))
                    log("caption height after reload: \(back2.clips.first { $0.id == m.selectedClipID }?.framing(for: ang).captionY ?? -1)")
                    m.undo()
                    log("after undo: \(Captions.track(for: m.selectedClip!, project: m.project).pages.filter { $0.positionY != nil }.count) captions with a camera height")
                    m.undo(); m.undo(); m.undo(); m.undo(); m.undo(); m.undo()
                }
                // --- 1.2: camera / sound for a selected stretch, shots framed on their own, ↑ / ↓ to cuts ---
                do {
                    let c0 = m.selectedClip!
                    let vids = m.project.videoIndices
                    let L = c0.outputDuration
                    func ang(_ c: Clip, _ o: Double) -> Int { Schedule.angle(at: c.masterTime(forOutput: o), clip: c, auto: m.auto, project: m.project) }
                    let camB = vids.count > 1 ? vids[1] : vids[0]
                    let afterWas = ang(c0, L * 0.75)
                    m.tlSel = (L * 0.3)...(L * 0.5)
                    m.cutTo(angle: camB)
                    let c1 = m.selectedClip!
                    log("camera for selection: inside \(ang(c1, L * 0.4)) (want \(camB)), after \(ang(c1, L * 0.75)) (was \(afterWas)), before \(ang(c1, L * 0.1)) (was \(ang(c0, L * 0.1))), switches \(c1.switches.map { String(format: "%.2f:%@", $0.time, $0.angle.map(String.init) ?? "auto") })")
                    let snd = m.project.angles.indices.first { m.project.angles[$0].hasAudio } ?? 0
                    let sndAfterWas = c1.soundOn(at: c1.masterTime(forOutput: L * 0.75))
                    m.audioPreset(snd)
                    let c2 = m.selectedClip!
                    log("sound for selection: inside \(c2.soundOn(at: c2.masterTime(forOutput: L * 0.4))) after \(c2.soundOn(at: c2.masterTime(forOutput: L * 0.75))) (was \(sndAfterWas)), before \(c2.soundOn(at: c2.masterTime(forOutput: L * 0.1)))")
                    m.tlSel = nil
                    let shots = m.tlPieces
                    log("shots: " + shots.map { String(format: "%@ %.2f-%.2f", m.project.angles[$0.angle].shortName, $0.outStart, $0.outStart + $0.duration) }.joined(separator: ", "))
                    m.engine.seek(0.01); m.jumpEditPoint(next: true); let j1 = m.engine.time
                    m.jumpEditPoint(next: true); let j2 = m.engine.time
                    m.jumpEditPoint(next: false)
                    log(String(format: "down arrow: %.2f then %.2f, up back to %.2f; cuts %@", j1, j2, m.engine.time, m.editPoints().map { String(format: "%.2f", $0) }.joined(separator: " ")))
                    if let pc = shots.first {
                        m.engine.seek(pc.outStart + pc.duration / 2)
                        m.frameScope = .shot
                        var f = m.framing(of: pc); f.zoom = 1.8; f.x = 0.3
                        m.setShotFraming(pc, f)
                        let c3 = m.selectedClip!
                        let other = Schedule.pieces(project: m.project, clip: c3, auto: m.auto).first { $0.angle == pc.angle && $0.outStart > pc.outStart + 0.01 }
                        log(String(format: "shot framing: this shot zoom %.2f, camera zoom %.2f, later same-camera shot %@", m.framing(of: pc).zoom, c3.framing(for: pc.angle).zoom,
                                   other.map { String(format: "zoom %.2f", c3.framing(forShotFrom: $0.masterStart, to: $0.masterStart + $0.duration, angle: $0.angle).zoom) } ?? "none"))
                        let b = try CompositionBuilder.build(project: m.project, clip: c3, auto: m.auto, loaded: m.sources, format: c3.format)
                        log("composition: \(b.videoComposition.instructions.count) instructions, \(b.pieces.count) shots")
                        m.engine.seek(pc.outStart + pc.duration * 0.5)
                        m.bladeAtPlayhead()
                        let halves = m.tlPieces.filter { $0.angle == pc.angle && $0.outStart >= pc.outStart - 0.001 && $0.outStart < pc.outStart + pc.duration - 0.01 }
                        log("blade inside the shot: \(halves.count) shots, own framing \(halves.map { m.shotHasOwnFraming($0) })")
                        let back = try Store.decoder.decode(Project.self, from: Store.encoder.encode(m.project))
                        log("shot framing after reload: \(back.clips.first { $0.id == m.selectedClipID }?.shotFraming?.count ?? 0)")
                        m.frameScope = .camera
                        m.undo(); m.undo()
                        log("after undo: shot framing \(m.selectedClip?.shotFraming?.count ?? 0)")
                    }
                    m.undo(); m.undo()
                    log("after undo: switches \(m.selectedClip?.switches.count ?? -1), sound changes \(m.selectedClip?.soundChanges.count ?? -1)")
                }
                // --- 1.10: moving blocks (reordering a clip) ---
                do {
                    let c0 = m.selectedClip!
                    let L = c0.outputDuration
                    let undoBase = m.undoStack.count
                    m.engine.seek(L * 0.34); m.bladeAtPlayhead()
                    m.engine.seek(L * 0.67); m.bladeAtPlayhead()
                    let s0 = m.selectedClip!.segments
                    var problems: [String] = []
                    if s0.count < 3 { problems.append("blocks \(s0.count)") }
                    let C = s0.last!.master, A = s0.first!.master
                    let angC = Schedule.angle(at: (C.start + C.end) / 2, clip: m.selectedClip!, auto: m.auto, project: m.project)
                    // every caption hand-edited first (one of them runs across the edge of the block that moves)
                    if let it = m.captionItems.first(where: { $0.start < s0.last!.outStart && $0.end > s0.last!.outStart })
                        ?? m.captionItems.last { m.setCaptionText(it.id, it.text + " x") }
                    let wordsBefore = Captions.track(for: m.selectedClip!, project: m.project).words.count
                    m.moveSegment(s0.count - 1, before: 0)
                    let c1 = m.selectedClip!
                    let s1 = c1.segments
                    if abs(s1[0].master.start - C.start) > 0.002 { problems.append("first block not the moved one") }
                    if c1.playsInOrder { problems.append("still in order") }
                    if abs(c1.outputDuration - L) > 0.002 { problems.append(String(format: "length %.3f vs %.3f", c1.outputDuration, L)) }
                    if abs(c1.masterTime(forOutput: 0.01) - (C.start + 0.01)) > 0.002 { problems.append("output 0 not at the moved block") }
                    if m.selectedSegmentIndex != 0 { problems.append("moved block not selected (\(m.selectedSegmentIndex.map(String.init) ?? "none"))") }
                    let pcs = Schedule.pieces(project: m.project, clip: c1, auto: m.auto)
                    if pcs.first?.angle != angC { problems.append("camera didn't travel with the block") }
                    let b = try CompositionBuilder.build(project: m.project, clip: c1, auto: m.auto, loaded: m.sources, format: c1.format)
                    if abs(b.duration - L) > 0.01 { problems.append(String(format: "composition %.3f", b.duration)) }
                    _ = CompositionBuilder.audioMix(b, mix: c1.audio, angles: m.project.angles, clip: c1)
                    let so = c1.soundOutputSegments()
                    if abs((so.last?.end ?? 0) - L) > 0.01 || abs(so.first?.start ?? 1) > 0.001 { problems.append("sound segments \(so.count)") }
                    let tr = Captions.track(for: c1, project: m.project)
                    let ordered = zip(tr.pages, tr.pages.dropFirst()).allSatisfy { $0.start <= $1.start + 1e-6 }
                    let mixed = tr.pages.filter { pg in Set(pg.wordIndexes.map { tr.words[$0].part }).count > 1 }.count
                    if !ordered || mixed > 0 { problems.append("captions ordered \(ordered) mixed \(mixed)") }
                    // each word shows where its moment of the recording plays now
                    let outOfPlace = tr.words.filter { w in
                        guard let o = c1.outputTime(forMaster: (w.mStart + w.mEnd) / 2) else { return false }
                        return abs(o - (w.start + w.end) / 2) > 0.5
                    }.count
                    if tr.words.count != wordsBefore || outOfPlace > 0 { problems.append("caption words \(tr.words.count) vs \(wordsBefore), \(outOfPlace) out of place") }
                    let ws = m.tlWords()
                    if !zip(ws, ws.dropFirst()).allSatisfy({ $0.start <= $1.start + 1e-6 }) { problems.append("timeline words out of order") }
                    let back = try Store.decoder.decode(Project.self, from: Store.encoder.encode(m.project))
                    if back.clips.first(where: { $0.id == c1.id })?.ranges != c1.ranges { problems.append("order lost on reload") }
                    // hand-edit a caption in the reordered clip
                    if let it = m.captionItems.first { m.setCaptionText(it.id, it.text + " test") }
                    let handOK = m.captionItems.contains { $0.text.hasSuffix(" test") }
                    if !handOK { problems.append("caption edit lost") }
                    m.undo()
                    // ⌥→ moves it one later, cutting inside it keeps the order, trimming the end to the playhead works in play order
                    m.moveSelectedSegment(by: 1)
                    if abs(m.selectedClip!.segments[1].master.start - C.start) > 0.002 { problems.append("⌥→ didn't move it") }
                    m.moveSelectedSegment(by: -1)
                    let c2 = m.selectedClip!
                    m.tlSel = (c2.segments[0].outStart + 0.1)...(c2.segments[0].outStart + 0.3)
                    m.cutTimelineSelection()
                    let c3 = m.selectedClip!
                    if abs(c3.outputDuration - (L - 0.2)) > 0.01 || abs(c3.ranges[0].start - C.start) > 0.002 { problems.append(String(format: "cut in moved block: length %.3f", c3.outputDuration)) }
                    m.undo()
                    // put it back at the end: plays in order again and the blade points are still there
                    m.moveSegment(0, before: m.selectedClip!.segments.count)
                    let c4 = m.selectedClip!
                    if !c4.playsInOrder || c4.segments.count != s0.count || abs(c4.segments[0].master.start - A.start) > 0.002 { problems.append("moving back: in order \(c4.playsInOrder), blocks \(c4.segments.count)") }
                    while m.undoStack.count > undoBase { m.undo() }
                    if m.selectedClip!.ranges != c0.ranges || m.selectedClip!.splits != c0.splits { problems.append("undo didn't restore the clip") }
                    log("reorder: \(s0.count) blocks, moved last to first, \(pcs.count) shots, \(tr.pages.count) captions, \(so.count) sound stretches " + (problems.isEmpty ? "ok" : "FAILED " + problems.joined(separator: "; ")))
                }
            }
            m.zoomTimeline(by: 4, around: 2)
            log(String(format: "zoom %.1f start %.2f visible %.2f", m.tlZoom, m.tlStart, m.tlVisible))
            let words = Captions.words(for: c, project: m.project, uppercase: false)
            try Captions.srt(words: words, style: m.project.captionStyle, renderSize: c.format.renderSize, total: c.outputDuration)
                .write(to: outDir.appendingPathComponent("selftest-clip.srt"), atomically: true, encoding: .utf8)
            try Store.encoder.encode(m.project).write(to: outDir.appendingPathComponent("project.json"))
            // changing the framing rebuilds the preview: the playhead must stay where it was
            if let sc = m.selectedClip, m.engine.duration > 2 {
                let mid = m.engine.duration * 0.6
                m.engine.seek(mid)
                try await Task.sleep(nanoseconds: 400_000_000)
                let old = sc.framing(for: 0)
                for z in [0.9, 0.7, 0.5] {          // like dragging the slider
                    var f = old; f.zoom = z
                    m.setFraming(0, f)
                    try await Task.sleep(nanoseconds: 60_000_000)
                }
                try await Task.sleep(nanoseconds: 1_000_000_000)
                log(String(format: "playhead after framing changes: %.2f (was %.2f) %@", m.engine.time, mid, abs(m.engine.time - mid) < 0.1 ? "kept" : "MOVED"))
                m.setFraming(0, old)
            }
            // typed slider values
            let sx = SliderParse.side("left", "right"), sz = SliderParse.zoom(fit: 0.316)
            log("typed: " + [("35% left", sx("35% left")), ("-35", sx("-35")), ("40 right", sx("40 right")), ("0.6", sz("0.6")), ("1.4×", sz("1.4×")),
                             ("60%", sz("60%")), ("fit", sz("fit")), ("30% down", SliderParse.percentDown("30% down")), ("0.3", SliderParse.percentDown("0.3")),
                             ("abc", sz("abc"))]
                .map { "\($0.0)→\($0.1.map { String(format: "%.3f", $0) } ?? "nil")" }.joined(separator: " "))
            // caption font weights: family menu, closest weight, variable-font weight axis, MCP font/weight
            do {
                let avenir = FontCatalog.members("Avenir Next").filter { !$0.italic }.map { $0.style }
                let near = FontCatalog.closestMember(in: "Avenir Next", to: "Futura-Bold")?.postScript ?? "nil"
                var st = CaptionStyle(); st.fontName = "Skia-Regular"
                let ax = FontCatalog.weightAxis(st.fontName)
                let w0 = Captions.measure("WINNOW CAPTIONS", font: Captions.font(st, width: 1080))
                st.fontWeight = ax?.max
                let f1 = Captions.font(st, width: 1080)
                let w1 = Captions.measure("WINNOW CAPTIONS", font: f1)
                let applied = (CTFontCopyVariation(f1 as CTFont) as? [NSNumber: NSNumber])?[NSNumber(value: FontCatalog.wghtTag)]?.doubleValue
                log("font weights: Avenir Next \(avenir); closest to Futura-Bold \(near); Skia axis \(ax.map { "\($0.min)-\($0.max)" } ?? "none"), "
                    + String(format: "width %.0f → %.0f at heaviest (applied %@)", w0, w1, applied.map { String(format: "%.2f", $0) } ?? "nil"))
                let a1 = try Control.applyStyle(CaptionStyle(), Args(["font": "Helvetica Neue", "weight": "bold"]))
                let a2 = try Control.applyStyle(CaptionStyle(), Args(["font": "Avenir Next", "weight": 900] as [String: Any]))
                let a3 = try Control.applyStyle(CaptionStyle(), Args(["font": "Skia", "weight": "black"]))
                let a4 = try Control.applyStyle(a2, Args(["font": "Helvetica Neue"]))
                log("mcp weight: Helvetica Neue bold→\(a1.fontName)  Avenir Next 900→\(a2.fontName)  Skia black→\(a3.fontName) \(a3.fontWeight.map { String(format: "%.2f", $0) } ?? "-")  heavy→Helvetica Neue keeps weight→\(a4.fontName)")
                for fam in ["Noto Sans"] {
                    let ms = FontCatalog.members(fam)
                    let axn = FontCatalog.weightAxis(ms.first?.postScript ?? fam)
                    log("installed \(fam): \(ms.map { "\($0.style)=\($0.postScript) w\($0.weight)" }.joined(separator: ", ")); axis \(axn.map { "\($0.min)-\($0.max)" } ?? "none")")
                }
            } catch { log("font weight test failed: \(error)") }
            // Export Marked Use: duplicate the clip twice (same title), mark two Use, export as .srt then one as video
            do {
                let first = m.project.clips[0].id
                m.duplicateClip(first); m.duplicateClip(first)
                let ids = m.project.clips.map { $0.id }
                m.setStatus(.used, for: ids[0]); m.setStatus(.used, for: ids[1])
                m.renameClip(ids[1], to: m.project.clips[0].title)
                let use = m.useClips
                let bdir = outDir.appendingPathComponent("batch", isDirectory: true)
                try? FileManager.default.removeItem(at: bdir)
                try FileManager.default.createDirectory(at: bdir, withIntermediateDirectories: true)
                let jobs = ProjectModel.batchFiles(use, folder: bdir, ext: "srt")
                await m.runBatchExport(jobs, kind: .captions, alsoSRT: false, burnIn: nil, folder: bdir)
                let again = ProjectModel.batchFiles(use, folder: bdir, ext: "srt", avoidExisting: true)
                let vjobs = ProjectModel.batchFiles(Array(use.prefix(1)), folder: bdir, ext: "mp4")
                await m.runBatchExport(vjobs, kind: .video, alsoSRT: true, burnIn: false, folder: bdir)
                let files = ((try? FileManager.default.contentsOfDirectory(atPath: bdir.path)) ?? []).sorted()
                log("batch export: \(use.count) marked Use → \(jobs.map { $0.url.lastPathComponent }); keep-both names \(again.map { $0.url.lastPathComponent }); folder \(files); notice \(m.notice ?? "-"); burn-in unchanged \(m.project.clips[0].captions)")
            }
            // frames: grab (G), save one, save the grabs; thumbnails: frame, title, look, logo, saved beside an export
            do {
                func dims(_ u: URL) -> String {
                    guard let src = CGImageSourceCreateWithURL(u as CFURL, nil), let im = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return "unreadable" }
                    return "\(im.width)x\(im.height)"
                }
                let sdir = outDir.appendingPathComponent("stills", isDirectory: true)
                try? FileManager.default.removeItem(at: sdir)
                try FileManager.default.createDirectory(at: sdir, withIntermediateDirectories: true)
                let cid = m.project.clips[0].id
                m.select(clip: cid)
                m.engine.seek(0.5); m.toggleGrab()
                m.engine.seek(1.5); m.toggleGrab()
                m.engine.seek(1.505); let was = m.playheadIsGrabbed; m.toggleGrab()      // same frame: un-grabs
                m.engine.seek(2.0); m.toggleGrab()
                let g = m.grabsInView.map { String(format: "%.2f", $0.out) }
                let c = m.project.clips.first { $0.id == cid }!
                let files = await m.saveGrabs(clip: c, outs: m.grabsInView.map { $0.out }, to: sdir.appendingPathComponent("Frame Grabs"), format: .png, captions: true)
                let one = sdir.appendingPathComponent("one.jpg")
                let ok1 = await m.saveFrame(clip: c, at: 1.0, to: one, format: .small, captions: false)
                m.select(clip: nil)
                m.engine.seek(3.0); m.toggleGrab()
                let full = sdir.appendingPathComponent("full.png")
                let ok2 = await m.saveFrame(clip: nil, at: 3.0, to: full, format: .png, captions: false)
                log("grabs: in clip \(g) (re-press un-grabbed: \(was)); full recording \(m.grabsInView.count); saved \(files.map { $0.lastPathComponent + " " + dims($0) }); "
                    + "one small \(ok1) \(dims(one)); full-recording camera frame \(ok2) \(dims(full)) (camera \(Int(m.project.angles[0].width))x\(Int(m.project.angles[0].height)))")
                // a logo: a gold circle on a see-through background
                let logoURL = sdir.appendingPathComponent("logo.png")
                if let ctx = CGContext(data: nil, width: 300, height: 150, bitsPerComponent: 8, bytesPerRow: 0, space: Stills.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                    ctx.setFillColor(CGColor(srgbRed: 0.79, green: 0.6, blue: 0.18, alpha: 1)); ctx.fillEllipse(in: CGRect(x: 10, y: 10, width: 130, height: 130))
                    ctx.setFillColor(CGColor(srgbRed: 0.24, green: 0.55, blue: 0.25, alpha: 1)); ctx.fill(CGRect(x: 160, y: 40, width: 130, height: 70))
                    if let im = ctx.makeImage() { try Stills.write(im, to: logoURL, format: .png) }
                }
                m.select(clip: cid)
                let d0 = m.thumbnailStyle, cap = m.project.captionStyle
                log("thumbnail default follows captions \(m.thumbnailStyleIsCaptions): font \(d0.fontName)=\(cap.fontName) size \(d0.textSize)=\(cap.fontSize) height \(d0.titleY)=\(cap.positionY) caps \(d0.uppercase)=\(cap.uppercase) outline \(d0.outline)")
                m.engine.seek(1.2); m.useFrameAsThumbnail()
                m.setThumbnailTitle(cid, "Why the gospel changes everything")
                var st = try Control.applyThumbStyle(m.thumbnailStyle, Args(["logo": logoURL.path, "logoCorner": "topLeft", "contrast": 1.2, "font": "Avenir Next", "weight": "heavy"] as [String: Any]))
                m.setThumbnailStyle(st)
                let tc = m.project.clips.first { $0.id == cid }!
                let tv = sdir.appendingPathComponent("thumb-vertical.jpg")
                _ = await m.saveThumbnail(tc, to: tv, quiet: true)
                var wide = tc; wide.format = .horizontal
                let tw = sdir.appendingPathComponent("thumb-wide.jpg")
                _ = await m.saveThumbnail(wide, to: tw, quiet: true)
                st = try Control.applyThumbStyle(st, Args(["preset": "big outlined", "align": "left"]))
                m.setThumbnailStyle(st)
                let tb = sdir.appendingPathComponent("thumb-big.png")
                _ = await m.saveThumbnail(tc, to: tb, quiet: true)
                // a frame from outside the clip (camera B), then a picture file
                let outsideAt = min(m.project.masterDuration - 0.5, tc.end + 1.5)
                m.setThumbnailRecordingTime(cid, master: outsideAt)
                m.setThumbnailAngle(cid, m.project.videoIndices.last)
                let to = sdir.appendingPathComponent("thumb-outside.jpg")
                let okOut = await m.saveThumbnail(m.project.clips.first { $0.id == cid }!, to: to, quiet: true)
                let srcOut = m.project.clips.first { $0.id == cid }!.thumbnail?.source.rawValue ?? "-"
                m.setThumbnailImage(cid, full.path)
                let tf = sdir.appendingPathComponent("thumb-file.jpg")
                let okFile = await m.saveThumbnail(m.project.clips.first { $0.id == cid }!, to: tf, quiet: true)
                log(String(format: "thumbnail sources: recording %.2f (clip ends %.2f) %@ %@ %@; file %@ %@", outsideAt, tc.end, srcOut, okOut ? "ok" : "FAILED", dims(to),
                           okFile ? "ok" : "FAILED", dims(tf)))
                m.setThumbnailImage(cid, nil)
                m.saveNow()
                let reloaded = try Store.load(m.folder)
                let besides = ((try? FileManager.default.contentsOfDirectory(atPath: outDir.appendingPathComponent("batch").path)) ?? []).filter { $0.contains("thumbnail") }
                log("thumbnail: frame \(String(format: "%.2f", m.thumbnailOutTime(tc))) title \"\(m.thumbnailTitle(tc))\"; vertical \(dims(tv)) wide \(dims(tw)) big \(dims(tb)); logo kept by preset \(st.logoPath != nil) font \(st.fontName); "
                    + "saved in project \(reloaded.clips.first { $0.id == cid }?.thumbnail?.title != nil) style \(reloaded.thumbnailStyle?.logoPath != nil); beside batch export \(besides)")
                // the export rule: a thumbnail goes out with the video only when the clip has one made (or it's asked for)
                let rdir = sdir.appendingPathComponent("thumbrule", isDirectory: true)
                try? FileManager.default.createDirectory(at: rdir, withIntermediateDirectories: true)
                let rext = m.thumbnailStyle.ext
                let beside: (String) -> Bool = { n in FileManager.default.fileExists(atPath: rdir.appendingPathComponent(n + " thumbnail." + rext).path) }
                let keep = m.project.clips.first { $0.id == cid }!.thumbnail
                m.updateClip(rebuild: false) { $0.thumbnail = nil }
                _ = await m.export(cid, to: rdir.appendingPathComponent("none.mp4"), alsoSRT: false, quiet: true)
                _ = await m.export(cid, to: rdir.appendingPathComponent("asked.mp4"), alsoSRT: false, thumbnail: true, quiet: true)
                m.markThumbnailMade(cid)
                let madeFlag = m.project.clips.first { $0.id == cid }!.thumbnailMade
                _ = await m.export(cid, to: rdir.appendingPathComponent("made.mp4"), alsoSRT: false, quiet: true)
                _ = await m.export(cid, to: rdir.appendingPathComponent("declined.mp4"), alsoSRT: false, thumbnail: false, quiet: true)
                m.updateClip(rebuild: false) { $0.thumbnail = keep }
                let ruleOK = !beside("none") && beside("asked") && madeFlag && beside("made") && !beside("declined")
                log("thumbnail export rule \(ruleOK ? "OK" : "FAILED"): none \(beside("none")) asked \(beside("asked")) made \(madeFlag)/\(beside("made")) declined \(beside("declined"))")
            } catch { log("stills test failed: \(error)") }
            // follow popups and brands
            var testBrand: UUID? = nil
            do {
                let pdir = outDir.appendingPathComponent("popups", isDirectory: true)
                try? FileManager.default.createDirectory(at: pdir, withIntermediateDirectories: true)
                let cid = m.project.clips[0].id
                m.select(clip: cid)
                // a profile picture: a face-ish gold circle on green
                let picURL = pdir.appendingPathComponent("pic.png")
                if let ctx = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: Stills.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                    ctx.setFillColor(CGColor(srgbRed: 0.24, green: 0.55, blue: 0.25, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
                    ctx.setFillColor(CGColor(srgbRed: 0.85, green: 0.65, blue: 0.2, alpha: 1)); ctx.fillEllipse(in: CGRect(x: 120, y: 40, width: 160, height: 200))
                    if let im = ctx.makeImage() { try Stills.write(im, to: picURL, format: .png) }
                }
                let lib = BrandLibrary.shared
                var br = lib.add(named: "Selftest Ministries")
                testBrand = br.id
                br.handle = "selftest"; br.subtitle = "12K subscribers"
                br.color = RGBA(r: 0.8, g: 0.1, b: 0.15); br.color2 = RGBA(r: 0.95, g: 0.6, b: 0.1)
                br.picture = try BrandStore.importPicture(picURL, for: br.id)
                br.captionStyle = CaptionStyleSheet.builtIns[1].style; br.captionLookName = CaptionStyleSheet.builtIns[1].name
                lib.save(br)
                m.applyBrand(br.id)
                let capApplied = m.project.captionStyle == br.captionStyle && m.project.brandID == br.id
                let len = m.selectedClip!.outputDuration
                let L = min(4.0, len - 0.2)
                let a = m.addPopup(.circle, at: 0.1, length: L)!
                let b = m.addPopup(.bar, at: 0.1, length: L)!
                m.placePopup(b, at: .bottom)
                let c1 = m.project.clips.first { $0.id == cid }!
                let pa = c1.popups!.first { $0.id == a }!, pb = c1.popups!.first { $0.id == b }!
                let sa = Popups.span(pa, clip: c1)
                let tap = Popups.tapTime(pa, start: sa.start, end: sa.end)
                let tapB = Popups.tapTime(pb, start: sa.start, end: sa.end)
                let R = c1.format.renderSize
                let ov = Overlay.layer(clip: c1, project: m.project, renderSize: R, total: c1.outputDuration, captions: true)
                let popLayers = ov.sublayers?.first { $0.name == "popups" }?.sublayers?.count ?? 0
                let vis = Popups.visible(clip: c1, project: m.project, renderSize: R, at: (tap ?? 1) + 0.3)
                log("popups: brand caption look applied \(capApplied); clip \(String(format: "%.2f", len)) s; circle \(String(format: "%.2f–%.2f", sa.start, sa.end)) tap \(tap.map { String(format: "%.2f", $0) } ?? "none"); bar tap \(tapB.map { String(format: "%.2f", $0) } ?? "none"); layers \(popLayers); visible \(vis.count) boxes \(vis.map { "\(Int($0.rect.width))x\(Int($0.rect.height))@\(Int($0.rect.midX)),\(Int($0.rect.midY))" })")
                // frames: popping in, hand arriving, after the tap, bell ringing, leaving
                var shots: [(String, Double)] = [("in", sa.start + 0.12), ("settled", sa.start + 0.7)]
                if let t = tap { shots += [("hand", t - 0.15), ("tapped", t + 0.35)] }
                if let t = tapB { shots += [("bell", t + Popups.bellDelay + 0.12), ("bellDone", t + Popups.bellDelay + 0.7)] }
                shots.append(("out", sa.end - 0.12))
                var made: [String] = []
                for (name, t) in shots {
                    let img = try await Exporter.frame(project: m.project, clip: m.project.clips.first { $0.id == cid }!, auto: m.auto, loaded: m.sources, at: t, captions: true, maxSide: 960)
                    let u = pdir.appendingPathComponent("popup-\(name).png")
                    try Stills.write(img, to: u, format: .png)
                    made.append(name)
                }
                // the brand stills (brand window previews)
                for k in PopupKind.allCases {
                    if let im = Popups.still(kind: k, brand: br, unit: 540) { try Stills.write(im, to: pdir.appendingPathComponent("still-\(k.rawValue).png"), format: .png) }
                }
                // viewer drag and timeline drag (one undo step each)
                let x0 = pa.x
                m.movePopup(a, dx: 108, dy: 0)
                let x1 = m.popup(a)!.x
                m.beginPopupDrag(a, mode: .move, atOutput: sa.start + 1)
                m.updatePopupDrag(toOutput: sa.start + 1.25, spp: 0.0001)
                m.updatePopupDrag(toOutput: sa.start + 1.5, spp: 0.0001)
                m.endPopupDrag()
                let moved = m.popupSpan(m.popup(a)!).start
                m.undo()
                let undone = m.popupSpan(m.popup(a)!).start
                m.beginPopupDrag(a, mode: .end, atOutput: sa.end)
                m.updatePopupDrag(toOutput: sa.end - 1, spp: 0.0001)
                m.endPopupDrag()
                let shorter = m.popup(a)!.length
                m.undo()
                // export with popups burned in, then read a frame back
                let mp4 = pdir.appendingPathComponent("popups.mp4")
                let ok = await m.export(cid, to: mp4, alsoSRT: false, quiet: true)
                var burned = "?"
                if ok, let t = tap {
                    let gen = AVAssetImageGenerator(asset: AVURLAsset(url: mp4))
                    gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
                    gen.maximumSize = CGSize(width: 960, height: 960)
                    if let im = try? await gen.image(at: CMTime(seconds: t + 0.35, preferredTimescale: 600)).image {
                        try Stills.write(im, to: pdir.appendingPathComponent("export-tapped.png"), format: .png); burned = "saved"
                    }
                }
                m.saveNow()
                let re = try Store.load(m.folder)
                let reC = re.clips.first { $0.id == cid }
                log(String(format: "popups: frames %@; drag in viewer x %.3f→%.3f; timeline move %.2f→%.2f (undo %.2f); end drag length %.2f→%.2f; export %@ frame %@; reload %d popups brand %@",
                           made.joined(separator: ","), x0, x1, sa.start, moved, undone, pa.length, shorter, ok ? "ok" : "FAILED", burned,
                           reC?.popups?.count ?? -1, re.brandID == br.id ? "kept" : "LOST"))
            } catch { log("popups test failed: \(error)") }
            // pictures laid over a clip
            do {
                var problems: [String] = []
                let idir = outDir.appendingPathComponent("images", isDirectory: true)
                try? FileManager.default.createDirectory(at: idir, withIntermediateDirectories: true)
                let cid = m.project.clips[0].id
                m.select(clip: cid)
                m.updateClip(rebuild: false) { $0.popups = nil }        // popups would cover the spots we look at
                let keepStyle = m.project.captionStyle
                m.edit(rebuild: false) { $0.captionStyle.positionY = 0.97 }
                m.rebuild()
                // a test picture: blue with a yellow disc in the middle
                let picURL = idir.appendingPathComponent("test picture.png")
                if let ctx = CGContext(data: nil, width: 1600, height: 900, bitsPerComponent: 8, bytesPerRow: 0, space: Stills.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                    ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.2, blue: 0.9, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 1600, height: 900))
                    ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.85, blue: 0.1, alpha: 1)); ctx.fillEllipse(in: CGRect(x: 500, y: 150, width: 600, height: 600))
                    if let im = ctx.makeImage() { try Stills.write(im, to: picURL, format: .png) }
                }
                let len = m.selectedClip!.outputDuration
                let L = len * 0.25
                let ta = len * 0.05, tb = len * 0.38, tc = len * 0.7
                guard let a = m.addImages([picURL], at: ta, length: L).first,
                      let b = m.addImages([picURL], at: tb, length: L, fit: .placed).first,
                      let c = m.addImages([picURL], at: tc, length: L, fit: .fit).first else { throw ClipsError("pictures not added") }
                m.placeImage(b, at: .bottomRight)
                m.updateImage(b) { $0.size = 0.3; $0.rounded = true }
                let c1 = m.project.clips.first { $0.id == cid }!
                let R = c1.format.renderSize
                let ov = Overlay.layer(clip: c1, project: m.project, renderSize: R, total: c1.outputDuration, captions: true)
                if ov.sublayers?.first?.name != "images" || ov.sublayers?.first?.sublayers?.count != 3 { problems.append("layer order/count") }
                let copied = (c1.images ?? []).allSatisfy { $0.path.hasPrefix(m.folder.path) && FileManager.default.fileExists(atPath: $0.path) }
                if !copied { problems.append("copy into project") }
                let ks = ImageOverlays.opacityKeys(T0: 1, T1: 3, fade: 0.25, opacity: 0.8, total: 5)
                let kc = ImageOverlays.opacityKeys(T0: 0, T1: 5, fade: 0, opacity: 1, total: 5)
                if ks.1 != [0, 0, 0.8, 0.8, 0, 0] || kc.1 != [1, 1] { problems.append("opacity keys \(ks) \(kc)") }
                func px(_ img: CGImage, _ x: Int, _ y: Int) -> (Int, Int, Int) {
                    var p = [UInt8](repeating: 0, count: 4)
                    let ctx = CGContext(data: &p, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: Stills.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    ctx.draw(img, in: CGRect(x: -x, y: -(img.height - 1 - y), width: img.width, height: img.height))
                    return (Int(p[0]), Int(p[1]), Int(p[2]))
                }
                func yellow(_ c: (Int, Int, Int)) -> Bool { c.0 > 170 && c.1 > 150 && c.2 < 100 }
                func blue(_ c: (Int, Int, Int)) -> Bool { c.2 > 120 && c.2 > c.0 + 50 }
                var notes: [String] = []
                for (name, id, t) in [("fill", a, ta + L / 2), ("placed", b, tb + L / 2), ("fit", c, tc + L / 2)] {
                    let img = try await Exporter.frame(project: m.project, clip: m.project.clips.first { $0.id == cid }!, auto: m.auto, loaded: m.sources, at: t, captions: true, maxSide: 1920)
                    try Stills.write(img, to: idir.appendingPathComponent("image-\(name).png"), format: .png)
                    let k = CGFloat(img.width) / R.width
                    func at(_ x: CGFloat, _ y: CGFloat) -> (Int, Int, Int) { px(img, Int(x * k), Int(y * k)) }
                    let o = m.image(id)!
                    switch name {
                    case "fill":
                        let mid = at(R.width / 2, R.height / 2), corner = at(30, 30)
                        if !yellow(mid) || !blue(corner) { problems.append("fill \(mid) \(corner)") }
                        notes.append("fill mid \(mid) corner \(corner)")
                    case "placed":
                        let box = ImageOverlays.frame(o, renderSize: R).box
                        let mid = at(box.midX, box.midY), edge = at(box.minX + 6, box.minY + box.height / 2)
                        if !yellow(mid) || !blue(edge) { problems.append("placed \(mid) \(edge)") }
                        notes.append("placed box \(Int(box.width))x\(Int(box.height))@\(Int(box.midX)),\(Int(box.midY)) mid \(mid)")
                    default:
                        let mid = at(R.width / 2, R.height / 2), top = at(R.width / 2, 80)
                        if !yellow(mid) || !(top.2 > top.0) { problems.append("fit \(mid) \(top)") }
                        notes.append("fit mid \(mid) top \(top)")
                    }
                }
                // viewer move and timeline move, one undo step each
                let x0 = m.image(b)!.x
                m.moveImage(b, dx: -200, dy: 0)
                let x1 = m.image(b)!.x
                m.undo()
                if abs(m.image(b)!.x - x0) > 0.0001 || abs(x1 - x0) < 0.05 { problems.append("viewer move \(x0)→\(x1)") }
                let s0 = m.imageSpan(m.image(a)!).start
                m.beginImageDrag(a, mode: .move, atOutput: s0 + 0.1)
                m.updateImageDrag(toOutput: s0 + 0.3, spp: 0.0001)
                m.endImageDrag()
                let s1 = m.imageSpan(m.image(a)!).start
                m.undo()
                let s2 = m.imageSpan(m.image(a)!).start
                if abs(s1 - s0 - 0.2) > 0.02 || abs(s2 - s0) > 0.001 { problems.append(String(format: "timeline move %.2f→%.2f undo %.2f", s0, s1, s2)) }
                // a real export, then a frame read back from it
                let mp4 = idir.appendingPathComponent("images.mp4")
                let ok = await m.export(cid, to: mp4, alsoSRT: false, thumbnail: false, quiet: true)
                var burned = "no"
                if ok {
                    let gen = AVAssetImageGenerator(asset: AVURLAsset(url: mp4))
                    gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
                    if let im = try? await gen.image(at: CMTime(seconds: tc + L / 2, preferredTimescale: 600)).image {
                        try Stills.write(im, to: idir.appendingPathComponent("export-fit.png"), format: .png)
                        let k = CGFloat(im.width) / R.width
                        let mid = px(im, Int(R.width / 2 * k), Int(R.height / 2 * k))
                        burned = yellow(mid) ? "yes" : "NO \(mid)"
                        if !yellow(mid) { problems.append("export \(mid)") }
                    }
                } else { problems.append("export failed") }
                m.saveNow()
                let re = try Store.load(m.folder)
                let n = re.clips.first { $0.id == cid }?.images?.count ?? -1
                if n != 3 { problems.append("reload \(n)") }
                m.removeImage(c)
                if m.selectedClip?.images?.count != 2 { problems.append("remove") }
                m.updateClip(rebuild: false) { $0.images = nil }
                m.edit(rebuild: false) { $0.captionStyle = keepStyle }
                log("images: " + notes.joined(separator: "; ") + String(format: "; viewer move %.3f→%.3f; timeline %.2f→%.2f; export %@; reload %d — ", x0, x1, s0, s1, burned, n)
                    + (problems.isEmpty ? "ok" : "FAILED " + problems.joined(separator: "; ")))
            } catch { log("images test FAILED: \(error)") }
            if let id = testBrand { BrandLibrary.shared.remove(id); log("test brand removed: \(BrandStore.brand(id) == nil)") }
            // marking done: a marker beside the project, which itself doesn't change
            do {
                m.saveNow()
                let before = try Data(contentsOf: Store.projectFile(folder))
                func listed() -> ProjectSummary? { Store.list().first { $0.folder.lastPathComponent == folder.lastPathComponent } }
                let d0 = listed()?.done != nil
                let set = Store.setDone(folder, true)
                let d1 = listed()?.done
                m.saveNow()
                let kept = listed()?.done == d1
                let back = Store.setDone(folder, false)
                let d2 = listed()?.done != nil
                let same = try Data(contentsOf: Store.projectFile(folder)) == before
                let ok = !d0 && set && d1 != nil && abs(d1!.timeIntervalSinceNow) < 60 && kept && back && !d2 && same && listed() != nil
                log("mark done: \(ok ? "ok" : "FAILED \(d0) \(set) \(String(describing: d1)) \(kept) \(back) \(d2) \(same)")")
            } catch { log("mark done FAILED: \(error)") }
            Store.delete(folder)
            log("SELFTEST OK")
            return 0
        } catch {
            log("SELFTEST FAILED: \(error)")
            return 1
        }
    }
}
