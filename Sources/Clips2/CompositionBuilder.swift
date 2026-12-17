import Foundation
import AVFoundation
import CoreGraphics
import QuartzCore

/// An opened camera file.
struct LoadedAngle {
    var asset: AVURLAsset
    var video: AVAssetTrack?
    var audio: AVAssetTrack?
    var naturalSize: CGSize          // after rotation
    var rawSize: CGSize              // as stored in the file
    var transform: CGAffineTransform // preferredTransform
    var duration: Double
    var fps: Double
}

/// One frame at `fps`, keeping NTSC rates exact (29.97 stays 30000/1001 instead of becoming 30).
func frameDuration(_ fps: Double) -> CMTime {
    for num in [24000, 30000, 48000, 60000] where abs(fps - Double(num) / 1001) < 0.02 {
        return CMTime(value: 1001, timescale: CMTimeScale(num))
    }
    return CMTime(value: 1, timescale: CMTimeScale(max(1, fps.rounded())))
}

enum MediaLoader {
    static func load(_ a: AngleSource) async throws -> LoadedAngle { try await load(url: a.url) }
    static func load(url: URL) async throws -> LoadedAngle {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let v = try await asset.loadTracks(withMediaType: .video).first
        let au = try await asset.loadTracks(withMediaType: .audio).first
        let dur = try await asset.load(.duration).seconds
        var size = CGSize(width: 1920, height: 1080)
        var tf = CGAffineTransform.identity
        var raw = size
        var fps = 30.0
        if let v {
            let (ns, t, r) = try await v.load(.naturalSize, .preferredTransform, .nominalFrameRate)
            tf = t
            raw = ns
            let rect = CGRect(origin: .zero, size: ns).applying(t)
            size = CGSize(width: abs(rect.width), height: abs(rect.height))
            if r > 1 { fps = Double(r) }
        }
        return LoadedAngle(asset: asset, video: v, audio: au, naturalSize: size, rawSize: raw, transform: tf, duration: dur, fps: fps)
    }
}

struct BuiltEdit {
    let composition: AVMutableComposition
    let videoComposition: AVMutableVideoComposition
    let audioTracks: [Int: AVMutableCompositionTrack]   // angle -> track
    let pieces: [EditPiece]
    let renderSize: CGSize
    let duration: Double
}

enum CompositionBuilder {
    static let ts: CMTimeScale = 48_000
    static func t(_ s: Double) -> CMTime { CMTime(value: CMTimeValue((s * Double(ts)).rounded()), timescale: ts) }
    static func range(_ a: Double, _ b: Double) -> CMTimeRange {
        let s = t(a), e = t(b)
        return CMTimeRange(start: s, end: e)
    }
    /// Seconds -> whole samples on the 48 kHz grid. The edit is laid out in whole samples so every track and
    /// the picture instructions end at exactly the same point (rounding each piece on its own let the sound run
    /// a sample or two past the picture, and AVFoundation then refuses the export: "The video could not be composed.").
    static func g(_ s: Double) -> Int64 { Int64((s * Double(ts)).rounded()) }
    static func ct(_ v: Int64) -> CMTime { CMTime(value: CMTimeValue(v), timescale: ts) }

    /// Builds a playable edit. No rendering happens here: it only describes which pieces of
    /// which files to play, so it's instant and AVPlayer plays the original camera files.
    static func build(project p: Project, clip: Clip?, auto: [AngleSegment],
                      loaded: [LoadedAngle?], format: ClipFormat?, audible: Set<Int>? = nil) throws -> BuiltEdit {
        let comp = AVMutableComposition()
        let pieces = Schedule.pieces(project: p, clip: clip, auto: auto)

        // video: one composition track per angle
        var vTracks: [Int: AVMutableCompositionTrack] = [:]
        for (i, l) in loaded.enumerated() where l?.video != nil {
            vTracks[i] = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        }
        // which output ranges each angle is visible in
        var visible: [(CMTimeRange, EditPiece)] = []
        var outCursor: Int64 = 0                        // output position in whole samples
        for piece in pieces {
            let mS = g(piece.masterStart), mE = g(piece.masterStart + piece.duration)
            let oS = outCursor, len = max(0, mE - mS)
            outCursor += len
            guard len > 0 else { continue }
            // a stacked look plays both of its cameras at once
            var shown = false
            for a in p.stack(code: piece.angle)?.cameras ?? [piece.angle] {
                guard a >= 0, a < loaded.count, let l = loaded[a], let src = l.video, let track = vTracks[a] else { continue }
                let off = g(p.angles[a].offset)
                let s0 = max(0, mS + off), s1 = min(g(l.duration), mE + off)
                guard s1 > s0 + 48 else { continue }        // under a millisecond of picture: leave it black
                try track.insertTimeRange(CMTimeRange(start: ct(s0), end: ct(s1)), of: src, at: ct(oS + (s0 - (mS + off))))
                shown = true
            }
            if shown { visible.append((CMTimeRange(start: ct(oS), end: ct(oS + len)), piece)) }
        }
        let totalS = outCursor
        let total = Double(totalS) / Double(ts)

        // audio: every angle's sound runs the whole clip; the mix decides what you hear
        var aTracks: [Int: AVMutableCompositionTrack] = [:]
        let ranges = clip?.ranges ?? [TimeRange(start: 0, end: p.masterDuration)]
        for (i, l) in loaded.enumerated() {
            guard let l, let src = l.audio else { continue }
            // preview: leave out sources you can't hear, so a muted one can never leak into playback
            if let audible, !audible.contains(i) { continue }
            let track = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
            aTracks[i] = track
            let off = g(p.angles[i].offset), srcEnd = g(l.duration)
            var outPos: Int64 = 0
            for r in ranges {
                let rS = g(r.start), rE = g(r.end)
                guard rE > rS else { continue }
                let s0 = max(0, rS + off), s1 = min(srcEnd, rE + off)
                if s1 > s0 + 48 {
                    try track.insertTimeRange(CMTimeRange(start: ct(s0), end: ct(s1)), of: src, at: ct(outPos + (s0 - (rS + off))))
                }
                outPos += rE - rS
            }
        }
        // nothing may run past the picture: the instructions end at totalS
        let endT = ct(totalS)
        for tr in comp.tracks where totalS > 0 && tr.timeRange.end > endT {
            tr.removeTimeRange(CMTimeRange(start: endT, end: tr.timeRange.end))
        }

        // how the picture is placed in the frame
        let fmt = format
        let base = loaded.compactMap { $0 }.first?.naturalSize ?? CGSize(width: 1920, height: 1080)
        let render: CGSize = fmt?.renderSize ?? fitted(base)
        let vc = AVMutableVideoComposition()
        vc.renderSize = render
        let fps = min(60, max(24, loaded.compactMap { $0?.fps }.max() ?? 30))
        vc.frameDuration = frameDuration(fps)
        // say the picture is Rec. 709 (what cameras and phones record): without this, burning in captions
        // (the Core Animation pass) brightened the whole picture by about 14 %
        vc.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        vc.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        vc.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        var instructions: [AVMutableVideoCompositionInstruction] = []
        // shots zoomed out below 1× need the Core Image compositor (blurred copy behind the picture)
        var framed: [ObjectIdentifier: FramedInstruction] = [:]
        for (r, piece) in visible {
            let angle = piece.angle
            let ins = AVMutableVideoCompositionInstruction()
            ins.timeRange = r
            ins.backgroundColor = CGColor(gray: 0, alpha: 1)
            if let s = p.stack(code: angle) {
                // stacked look: each camera framed inside its own part of the frame (Core Image compositor)
                let parts = s.panels(render: render)
                var panels: [FramePanel] = []
                for (isTop, rect) in [(true, parts.top), (false, parts.bottom)] {
                    let a = isTop ? s.top : s.bottom
                    guard a < loaded.count, let track = vTracks[a], let l = loaded[a] else { continue }
                    let f = clip?.stackPartFraming(s, top: isTop) ?? Framing()
                    let move = CGAffineTransform(translationX: rect.minX, y: rect.minY)
                    panels.append(FramePanel(
                        trackID: track.trackID,
                        transform: placement(l, render: rect.size, framing: f).concatenating(move),
                        background: f.zoom < 0.999 ? placement(l, render: rect.size, framing: Framing()).concatenating(move) : nil,
                        rect: rect))
                }
                framed[ObjectIdentifier(ins)] = FramedInstruction(
                    timeRange: r, trackID: kCMPersistentTrackID_Invalid, transform: .identity, background: nil, renderSize: render,
                    panels: panels, fills: parts.line.map { [FrameFill(rect: $0, color: s.lineRGBA.cgColor)] } ?? [])
                instructions.append(ins)
                continue
            }
            if let track = vTracks[angle], angle < loaded.count, let l = loaded[angle] {
                let li = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
                // the shot's own framing if it has one, else the camera's
                let framing = fmt == nil ? Framing() : (clip?.framing(forShotFrom: piece.masterStart, to: piece.masterStart + piece.duration, angle: angle) ?? Framing())
                let tf = placement(l, render: render, framing: framing)
                li.setTransform(tf, at: r.start)
                ins.layerInstructions = [li]
                // a shot that follows a point: the framing moves frame by frame
                var motion: [(t: Double, tf: CGAffineTransform)] = []
                var zoomedOut = framing.zoom < 0.999
                if fmt != nil, let c = clip, let fp = followPath(c, piece: piece, l: l, render: render, base: framing) {
                    let o0 = r.start.seconds, o1 = r.end.seconds
                    for f in fp.frames {
                        let o = min(o1, max(o0, o0 + (f.t - piece.masterStart)))
                        motion.append((o, placement(l, render: render, framing: f.framing)))
                        if f.framing.zoom < 0.999 { zoomedOut = true }
                    }
                }
                framed[ObjectIdentifier(ins)] = FramedInstruction(
                    timeRange: r, trackID: track.trackID, transform: tf,
                    background: zoomedOut ? placement(l, render: render, framing: Framing()) : nil,
                    renderSize: render, motion: motion)
            }
            instructions.append(ins)
        }
        // instructions must cover the whole timeline with no gaps
        instructions = fillGaps(instructions, total: endT)
        if framed.values.contains(where: { $0.background != nil || $0.motion.count > 1 || !$0.panels.isEmpty }) {
            vc.customVideoCompositorClass = FramingCompositor.self
            vc.instructions = instructions.map { ins in
                if let f = framed[ObjectIdentifier(ins)] { f.timeRange = ins.timeRange; return f }
                return FramedInstruction.black(ins.timeRange, renderSize: render)
            }
        } else {
            vc.instructions = instructions
        }
        return BuiltEdit(composition: comp, videoComposition: vc, audioTracks: aTracks,
                         pieces: pieces, renderSize: render, duration: total)
    }

    /// The follow path for one shot, if its camera follows a point there.
    static func followPath(_ c: Clip, piece: EditPiece, l: LoadedAngle, render: CGSize, base: Framing) -> FollowPath? {
        let a = piece.masterStart, b = piece.masterStart + piece.duration
        guard let tr = c.follow(forShotFrom: a, to: b, angle: piece.angle) else { return nil }
        let zr = minZoom(source: l.naturalSize, render: render)...maxZoom
        let p = Follow.path(tr, base: base, from: a, to: b, source: l.naturalSize, render: render, zoomRange: zr)
        return p.frames.isEmpty ? nil : p
    }

    static func fitted(_ s: CGSize) -> CGSize {
        // keep previews light: at most 1920 wide, even numbers
        let k = min(1, 1920 / max(1, s.width))
        return CGSize(width: (s.width * k / 2).rounded() * 2, height: (s.height * k / 2).rounded() * 2)
    }

    static func fillGaps(_ list: [AVMutableVideoCompositionInstruction], total: CMTime) -> [AVMutableVideoCompositionInstruction] {
        var out: [AVMutableVideoCompositionInstruction] = []
        var cursor = CMTime.zero
        for ins in list.sorted(by: { $0.timeRange.start < $1.timeRange.start }) {
            if ins.timeRange.start > cursor {
                let g = AVMutableVideoCompositionInstruction()
                g.timeRange = CMTimeRange(start: cursor, end: ins.timeRange.start)
                g.backgroundColor = CGColor(gray: 0, alpha: 1)
                out.append(g)
            } else if ins.timeRange.start < cursor {
                ins.timeRange = CMTimeRange(start: cursor, end: max(cursor, ins.timeRange.end))
                if ins.timeRange.duration <= .zero { continue }
            }
            out.append(ins)
            cursor = ins.timeRange.end
        }
        if cursor < total {
            let g = AVMutableVideoCompositionInstruction()
            g.timeRange = CMTimeRange(start: cursor, end: total)
            g.backgroundColor = CGColor(gray: 0, alpha: 1)
            out.append(g)
        }
        return out
    }

    /// Zoom range: below 1× the picture gets smaller than the frame (blurred copy behind it).
    static let maxZoom = 2.5
    /// How far out a camera can zoom: at least to 0.5×, and far enough to show the whole picture.
    static func minZoom(source: CGSize, render: CGSize) -> Double {
        min(0.5, fitZoom(source: source, render: render))
    }
    /// The zoom at which the whole camera picture just fits inside the frame.
    static func fitZoom(source: CGSize, render: CGSize) -> Double {
        let W = max(1, source.width), H = max(1, source.height)
        let fit = min(render.width / W, render.height / H), fill = max(render.width / W, render.height / H)
        return Double(fit / fill)
    }

    /// Scale-to-fill the frame, then slide/zoom according to framing. Below 1× the picture is smaller than
    /// the frame and can slide anywhere inside it.
    static func placement(_ l: LoadedAngle, render: CGSize, framing: Framing) -> CGAffineTransform {
        let (s, tx, ty) = placementParts(natural: l.naturalSize, render: render, framing: framing)
        // preferredTransform may move the picture off-origin when it rotates; normalise first
        let rect = CGRect(origin: .zero, size: l.rawSize).applying(l.transform)
        let norm = l.transform.concatenating(CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
        return norm.concatenating(CGAffineTransform(scaleX: s, y: s)).concatenating(CGAffineTransform(translationX: tx, y: ty))
    }

    /// Upright camera pixels → frame pixels: scale `s`, then move by tx, ty (y down).
    static func placementParts(natural: CGSize, render: CGSize, framing: Framing) -> (s: CGFloat, tx: CGFloat, ty: CGFloat) {
        let W = max(1, natural.width), H = max(1, natural.height)
        let s = max(render.width / W, render.height / H) * CGFloat(max(0.05, framing.zoom))
        let sw = W * s, sh = H * s
        var tx = render.width / 2 - CGFloat(framing.x) * sw
        var ty = render.height / 2 - CGFloat(framing.y) * sh
        tx = min(max(0, render.width - sw), max(min(0, render.width - sw), tx))
        ty = min(max(0, render.height - sh), max(min(0, render.height - sh), ty))
        return (s, tx, ty)
    }

    /// Volume per source over the edit. With a clip, the sound can change partway through
    /// (short 40 ms fades at each change); changing it never needs a rebuild.
    static func audioMix(_ built: BuiltEdit, mix: AudioMix, angles: [AngleSource], clip: Clip? = nil) -> AVAudioMix {
        let m = AVMutableAudioMix()
        func isOn(_ on: [Bool], _ i: Int) -> Bool { i < on.count ? on[i] : false }
        // stretches of constant sound in output time
        var segs: [(out: Double, on: [Bool])] = [(0, mix.on)]
        if let clip {
            segs = clip.soundOutputSegments().map { ($0.start, $0.on) }
        }
        // The automatic level match (angles' gainDB, aimed at about -20 dBFS speech) only balances the
        // sources against each other: the loudest-matched source heard in the edit plays at its own
        // level. Before 1.12 it was applied as-is, which turned already-processed mics down 7-8 dB.
        func autoDB(_ i: Int) -> Double { i < angles.count ? angles[i].gainDB : 0 }
        var topAuto = -Double.infinity
        for sg in segs { for (i, _) in built.audioTracks where isOn(sg.on, i) { topAuto = max(topAuto, autoDB(i)) } }
        let shift = topAuto.isFinite ? topAuto : 0
        func gain(_ i: Int) -> Float {
            let db = mix.gain(i) + autoDB(i) - shift
            return powf(10, Float(db) / 20)
        }
        // AVAudioMix volumes top out at 1.0; keep the balance by scaling the loudest to 1
        var peak: Float = 0
        for sg in segs { for (i, _) in built.audioTracks where isOn(sg.on, i) { peak = max(peak, gain(i)) } }
        let k: Float = peak > 1 ? 1 / peak : 1
        let fade = 0.02
        var params: [AVMutableAudioMixInputParameters] = []
        for (i, track) in built.audioTracks {
            let p = AVMutableAudioMixInputParameters(track: track)
            var prev = isOn(segs[0].on, i) ? gain(i) * k : 0
            p.setVolume(prev, at: .zero)
            var lastEnd = 0.001
            for sg in segs.dropFirst() {
                let v = isOn(sg.on, i) ? gain(i) * k : 0
                if v != prev {
                    let a = max(lastEnd, sg.out - fade), b = sg.out + fade
                    if b > a + 0.001 {
                        p.setVolumeRamp(fromStartVolume: prev, toEndVolume: v, timeRange: range(a, b))
                        lastEnd = b
                    } else {
                        // changes closer together than a fade: a step, never inside the previous ramp
                        let at = max(sg.out, lastEnd + 0.001)
                        p.setVolume(v, at: t(at))
                        lastEnd = at + 0.001
                    }
                    prev = v
                }
            }
            params.append(p)
        }
        m.inputParameters = params
        return m
    }
}
