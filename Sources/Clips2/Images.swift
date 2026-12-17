import Foundation
import AppKit
import QuartzCore
import ImageIO
import CoreImage
import AVFoundation
import UniformTypeIdentifiers

/// How a picture laid over the clip sits in the frame.
enum ImageFit: String, Codable, CaseIterable, Identifiable {
    /// covers the whole frame (cropped to the clip's shape)
    case fill
    /// the whole picture, with a blurred copy of it filling the rest of the frame
    case fit
    /// a picture of its own size, anywhere in the frame (picture-in-picture, a logo, a slide in a corner)
    case placed
    var id: String { rawValue }
    var label: String {
        switch self { case .fill: return "Fill the frame"; case .fit: return "Whole picture"; case .placed: return "Placed" }
    }
    var icon: String {
        switch self { case .fill: return "rectangle.fill"; case .fit: return "rectangle.inset.filled"; case .placed: return "rectangle.inset.topright.filled" }
    }
}

/// A picture laid over a clip's picture for a while. The clip's sound keeps playing under it.
struct ImageOverlay: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    /// The project's own copy of the picture (in the project folder's "images" folder).
    var path: String
    /// The file's name when it was added (for labels).
    var name: String? = nil
    /// When it appears (master time, so it stays with the moment when the clip is trimmed).
    var time: Double
    /// How long it's on screen, seconds of the finished clip.
    var length: Double = 4
    /// nil = fills the frame.
    var fit: ImageFit? = nil
    /// Placed pictures: centre, fraction of the frame (0, 0 = top left).
    var x: Double = 0.5
    var y: Double = 0.5
    /// Placed pictures: width as a fraction of the frame's width (nil = 0.5).
    var size: Double? = nil
    /// 0.1–1 (nil = 1).
    var opacity: Double? = nil
    /// Seconds to fade in and out (nil = 0.25; 0 = cut straight in and out).
    var fade: Double? = nil
    /// Placed pictures: rounded corners (nil = no).
    var rounded: Bool? = nil
    /// Placed pictures: a soft shadow under it (nil = yes).
    var shadow: Bool? = nil

    var mode: ImageFit { fit ?? .fill }
    var width: Double { min(ImageOverlay.maxSize, max(ImageOverlay.minSize, size ?? 0.5)) }
    var alpha: Double { min(1, max(0.1, opacity ?? 1)) }
    var fadeTime: Double { min(ImageOverlay.maxFade, max(0, fade ?? 0.25)) }
    var isRounded: Bool { rounded ?? false }
    var hasShadow: Bool { shadow ?? true }
    var label: String { (name?.isEmpty == false ? name! : URL(fileURLWithPath: path).lastPathComponent) }

    static let minLength = 0.2, minSize = 0.08, maxSize = 1.0, maxFade = 2.0
}

enum ImageOverlays {

    // MARK: files

    static let fileTypes: [UTType] = [.png, .jpeg, .heic, .tiff, .gif, .bmp, .webP, .image]

    static func isPicture(_ u: URL) -> Bool {
        guard let t = UTType(filenameExtension: u.pathExtension.lowercased()) else { return false }
        return t.conforms(to: .image)
    }

    /// Copies a picture into the project folder so the project keeps working if the original moves. Returns the copy's path.
    static func importFile(_ u: URL, folder: URL) throws -> String {
        guard let src = CGImageSourceCreateWithURL(u as CFURL, nil), CGImageSourceGetCount(src) > 0,
              CGImageSourceCreateImageAtIndex(src, 0, nil) != nil else {
            throw ClipsError("“\(u.lastPathComponent)” isn't a picture Winnow can read.")
        }
        let dir = folder.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = u.pathExtension.isEmpty ? "png" : u.pathExtension.lowercased()
        let dest = dir.appendingPathComponent(UUID().uuidString + "." + ext)
        try FileManager.default.copyItem(at: u, to: dest)
        return dest.path
    }

    // MARK: picture cache

    private static let lock = NSLock()
    private static var sources: [String: CGImage] = [:]
    private static var composed: [String: CGImage] = [:]
    private static var thumbs: [String: CGImage] = [:]

    /// The picture, upright (camera orientation applied), at most `maxPixel` on its long side.
    static func picture(_ path: String, maxPixel: Int = 2400) -> CGImage? {
        let key = "\(path)|\(maxPixel)"
        lock.lock(); if let c = sources[key] { lock.unlock(); return c }; lock.unlock()
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceShouldCacheImmediately: true,
                                     kCGImageSourceThumbnailMaxPixelSize: maxPixel]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        lock.lock(); if sources.count > 24 { sources.removeAll() }; sources[key] = img; lock.unlock()
        return img
    }

    /// A small copy for the timeline lane and menus.
    static func thumb(_ path: String) -> CGImage? {
        lock.lock(); if let c = thumbs[path] { lock.unlock(); return c }; lock.unlock()
        guard let t = picture(path, maxPixel: 160) else { return nil }
        lock.lock(); thumbs[path] = t; lock.unlock()
        return t
    }

    static func pixelSize(_ path: String) -> CGSize? {
        guard let im = picture(path) else { return nil }
        return CGSize(width: im.width, height: im.height)
    }

    // MARK: layout

    /// Where the picture sits (render pixels, top-left origin): `box` is the picture itself, `layer` adds room for the shadow.
    static func frame(_ o: ImageOverlay, renderSize R: CGSize) -> (box: CGRect, layer: CGRect) {
        let full = CGRect(origin: .zero, size: R)
        guard o.mode == .placed else { return (full, full) }
        let px = pixelSize(o.path) ?? CGSize(width: 16, height: 9)
        let aspect = px.height / max(1, px.width)
        var w = CGFloat(o.width) * R.width, h = w * aspect
        if h > R.height { h = R.height; w = h / max(0.0001, aspect) }
        w = w.rounded(); h = h.rounded()
        var cx = CGFloat(o.x) * R.width, cy = CGFloat(o.y) * R.height
        cx = min(max(cx, w / 2), max(w / 2, R.width - w / 2))
        cy = min(max(cy, h / 2), max(h / 2, R.height - h / 2))
        let box = CGRect(x: (cx - w / 2).rounded(), y: (cy - h / 2).rounded(), width: w, height: h)
        let pad = o.hasShadow ? shadowPad(R) : 0
        return (box, box.insetBy(dx: -pad, dy: -pad))
    }

    static func shadowPad(_ R: CGSize) -> CGFloat { (min(R.width, R.height) * 0.035).rounded() }

    /// Start / end in the finished clip.
    static func span(_ o: ImageOverlay, clip: Clip) -> (start: Double, end: Double) {
        let total = clip.outputDuration
        let s = min(max(0, clip.outputTimeClamped(forMaster: o.time)), max(0, total - 0.05))
        return (s, min(total, s + max(ImageOverlay.minLength, o.length)))
    }

    /// Pictures on screen at clip time t, topmost last, with their boxes (render pixels).
    static func visible(clip: Clip, renderSize R: CGSize, at t: Double) -> [(id: UUID, rect: CGRect, movable: Bool)] {
        (clip.images ?? []).compactMap { o in
            let sp = span(o, clip: clip)
            guard t >= sp.start - 0.001 && t <= sp.end + 0.001 else { return nil }
            return (o.id, frame(o, renderSize: R).box, o.mode == .placed)
        }
    }

    // MARK: drawing

    private static let ci = CIContext(options: [.workingColorSpace: Stills.sRGB, .outputColorSpace: Stills.sRGB])

    static func aspectRect(_ img: CGSize, in r: CGRect, fill: Bool) -> CGRect {
        let k = fill ? max(r.width / img.width, r.height / img.height) : min(r.width / img.width, r.height / img.height)
        let w = img.width * k, h = img.height * k
        return CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h)
    }

    /// The picture drawn the way it shows, the size of its layer. Cached: moving it doesn't redraw it.
    static func composed(_ o: ImageOverlay, renderSize R: CGSize) -> CGImage? {
        let fr = frame(o, renderSize: R)
        let key = "\(o.path)|\(o.mode.rawValue)|\(Int(R.width))x\(Int(R.height))|\(Int(fr.box.width))x\(Int(fr.box.height))|\(o.isRounded)|\(o.hasShadow)"
        lock.lock(); if let c = composed[key] { lock.unlock(); return c }; lock.unlock()
        guard let pic = picture(o.path, maxPixel: Int(max(R.width, R.height) * (o.mode == .placed ? 1 : 1.2))) else { return nil }
        let psz = CGSize(width: pic.width, height: pic.height)
        let out: CGImage?
        switch o.mode {
        case .fill:
            out = Popups.bitmap(R) { ctx in
                Popups.drawImage(ctx, pic, aspectRect(psz, in: CGRect(origin: .zero, size: R), fill: true))
            }
        case .fit:
            // a blurred, dimmed copy filling the frame (like a camera zoomed out), the whole picture on top
            var back: CGImage? = nil
            let ciImg = CIImage(cgImage: pic)
            let fillR = aspectRect(psz, in: CGRect(origin: .zero, size: R), fill: true)
            let k = fillR.width / psz.width
            let scaled = ciImg.transformed(by: CGAffineTransform(scaleX: k, y: k))
                .transformed(by: CGAffineTransform(translationX: fillR.minX, y: R.height - fillR.maxY))
            let blurred = scaled.clampedToExtent()
                .applyingGaussianBlur(sigma: Double(max(R.width, R.height)) * 0.045)
                .cropped(to: CGRect(origin: .zero, size: R))
            back = ci.createCGImage(blurred, from: CGRect(origin: .zero, size: R))
            out = Popups.bitmap(R) { ctx in
                if let back { Popups.drawImage(ctx, back, CGRect(origin: .zero, size: R)) }
                ctx.setFillColor(CGColor(gray: 0, alpha: 0.18)); ctx.fill(CGRect(origin: .zero, size: R))
                Popups.drawImage(ctx, pic, aspectRect(psz, in: CGRect(origin: .zero, size: R), fill: false))
            }
        case .placed:
            let box = fr.box.offsetBy(dx: -fr.layer.minX, dy: -fr.layer.minY)
            let radius = o.isRounded ? min(box.width, box.height) * 0.07 : 0
            out = Popups.bitmap(fr.layer.size) { ctx in
                let path = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
                if o.hasShadow {
                    ctx.saveGState()
                    ctx.setShadow(offset: CGSize(width: 0, height: shadowPad(R) * 0.25), blur: shadowPad(R) * 0.7,
                                  color: CGColor(gray: 0, alpha: 0.55))
                    ctx.addPath(path); ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fillPath()
                    ctx.restoreGState()
                }
                ctx.saveGState()
                ctx.addPath(path); ctx.clip()
                Popups.drawImage(ctx, pic, box)
                ctx.restoreGState()
            }
        }
        if let out { lock.lock(); if composed.count > 40 { composed.removeAll() }; composed[key] = out; lock.unlock() }
        return out
    }

    // MARK: layers

    /// Every picture of the clip, fading in and out along the clip's timeline. Top-left coordinates (inside a flipped container).
    static func layer(clip: Clip, renderSize R: CGSize, total: Double) -> CALayer {
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: R)
        root.name = "images"
        for o in clip.images ?? [] {
            if let l = imageLayer(o, clip: clip, renderSize: R, total: total) { root.addSublayer(l) }
        }
        return root
    }

    /// Opacity over the clip: 0, fading (or cutting) up to `opacity` at T0, back down to 0 by T1.
    /// A cut shows on the frame at T0 and is gone on the frame at T1.
    static func opacityKeys(T0: Double, T1: Double, fade f: Double, opacity op: Double, total T: Double) -> ([Double], [Double]) {
        let eps = 1.0 / 240
        let inA = f > 0 ? T0 : T0 - eps, inB = f > 0 ? T0 + f : T0
        let outA = f > 0 ? T1 - f : T1 - eps, outB = T1
        var ts: [Double] = [], vs: [Double] = []
        func add(_ t: Double, _ v: Double) {
            let tt = min(T, max(0, t))
            if let l = ts.last, tt <= l { vs[vs.count - 1] = v; return }   // same moment: the later value wins
            ts.append(tt); vs.append(v)
        }
        add(0, inA <= 0 ? (inB <= 0 ? op : 0) : 0)
        add(inA, 0); add(inB, op)
        if outB >= T && f <= 0 { add(T, op) } else { add(outA, op); add(outB, 0); add(T, 0) }
        return (ts, vs)
    }

    static func imageLayer(_ o: ImageOverlay, clip: Clip, renderSize R: CGSize, total: Double) -> CALayer? {
        let sp = span(o, clip: clip)
        let T0 = sp.start, T1 = min(sp.end, total)
        guard T1 > T0 + 0.01, let img = composed(o, renderSize: R) else { return nil }
        let fr = frame(o, renderSize: R)
        let l = CALayer()
        l.name = "image:" + o.id.uuidString
        l.frame = fr.layer
        l.contents = img
        l.contentsGravity = .resize
        l.opacity = 0
        let f = min(o.fadeTime, (T1 - T0) / 2)
        let op = o.alpha
        let T = max(total, 0.001)
        let (ts, vs) = opacityKeys(T0: T0, T1: T1, fade: f, opacity: op, total: T)
        let a = CAKeyframeAnimation(keyPath: "opacity")
        a.values = vs.map { NSNumber(value: $0) }
        a.keyTimes = ts.map { NSNumber(value: min(1, max(0, $0 / T))) }
        a.calculationMode = .linear
        a.beginTime = AVCoreAnimationBeginTimeAtZero
        a.duration = T
        a.isRemovedOnCompletion = false
        a.fillMode = .both
        l.add(a, forKey: "image.opacity")
        return l
    }
}
