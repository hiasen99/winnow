import Foundation
import AVFoundation
import CoreImage

/// One camera drawn inside a part of the frame (a stacked look).
struct FramePanel {
    let trackID: CMPersistentTrackID
    /// source pixels (as stored, y down) → render pixels (y down), already moved into its part
    let transform: CGAffineTransform
    /// the picture filling its part, for a blurred copy behind (zoomed out); nil = black behind
    let background: CGAffineTransform?
    /// the part of the frame, render pixels, y down
    let rect: CGRect
}
/// A flat colour over part of the frame (the line between a stacked look's two cameras).
struct FrameFill {
    let rect: CGRect
    let color: CGColor
}

/// One shot for `FramingCompositor`: which camera track to draw, where, and whether a blurred copy
/// of the same picture fills the frame behind it (when the shot is zoomed out below 1×).
final class FramedInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    var timeRange: CMTimeRange
    let enablePostProcessing = true        // lets the captions (Core Animation) draw on top in exports
    let containsTweening = true
    var requiredSourceTrackIDs: [NSValue]? {
        var ids: [CMPersistentTrackID] = []
        for id in [trackID] + panels.map({ $0.trackID }) + [overlayTrackID] where id != kCMPersistentTrackID_Invalid && !ids.contains(id) { ids.append(id) }
        return ids.map { NSNumber(value: $0) }
    }
    /// the captions/popups track drawn on top (set by `Exporter.addOverlay`)
    var overlayTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid

    /// kCMPersistentTrackID_Invalid = a black gap
    let trackID: CMPersistentTrackID
    /// source pixels (as stored, y down) → render pixels (y down), the same transform a layer instruction would get
    let transform: CGAffineTransform
    /// the picture scaled to fill the frame, for the blurred background; nil = black behind
    let background: CGAffineTransform?
    let renderSize: CGSize
    /// A followed shot: the transform changes over time (composition seconds → transform), in between it's blended.
    let motion: [(t: Double, tf: CGAffineTransform)]
    /// A stacked look: several cameras, each in its own part of the frame (trackID is then invalid).
    let panels: [FramePanel]
    let fills: [FrameFill]

    init(timeRange: CMTimeRange, trackID: CMPersistentTrackID, transform: CGAffineTransform,
         background: CGAffineTransform?, renderSize: CGSize, motion: [(t: Double, tf: CGAffineTransform)] = [],
         panels: [FramePanel] = [], fills: [FrameFill] = []) {
        self.panels = panels
        self.fills = fills
        self.timeRange = timeRange
        self.trackID = trackID
        self.transform = transform
        self.background = background
        self.renderSize = renderSize
        self.motion = motion
    }

    /// The transform at composition time `t` (fixed unless the shot follows a point).
    func transform(at t: Double) -> CGAffineTransform {
        guard motion.count > 1, t.isFinite else { return motion.first?.tf ?? transform }
        if t <= motion[0].t { return motion[0].tf }
        let n = motion.count
        if t >= motion[n - 1].t { return motion[n - 1].tf }
        var lo = 0, hi = n - 1
        while hi - lo > 1 { let m = (lo + hi) / 2; if motion[m].t <= t { lo = m } else { hi = m } }
        let a = motion[lo].tf, b = motion[hi].tf
        let u = CGFloat((t - motion[lo].t) / max(1e-9, motion[hi].t - motion[lo].t))
        return CGAffineTransform(a: a.a + (b.a - a.a) * u, b: a.b + (b.b - a.b) * u, c: a.c + (b.c - a.c) * u,
                                 d: a.d + (b.d - a.d) * u, tx: a.tx + (b.tx - a.tx) * u, ty: a.ty + (b.ty - a.ty) * u)
    }

    static func black(_ r: CMTimeRange, renderSize: CGSize) -> FramedInstruction {
        FramedInstruction(timeRange: r, trackID: kCMPersistentTrackID_Invalid, transform: .identity, background: nil, renderSize: renderSize)
    }
}

/// Draws each frame with Core Image: used only when some shot is zoomed out (the built-in compositor can't blur)
/// or follows a point (the framing moves every frame).
/// The same path runs in the viewer, the export and render_frame.
final class FramingCompositor: NSObject, AVVideoCompositing {
    /// How soft the background is: blur radius as a fraction of the frame's long side.
    static let blurFraction: CGFloat = 0.045
    /// The background is dimmed a little so the picture in front stands out.
    static let backgroundLevel: CGFloat = 0.82

    private static let context = CIContext(options: [
        .workingColorSpace: NSNull(),      // pass colours straight through, like the built-in compositor
        .outputColorSpace: NSNull(),
        .cacheIntermediates: false,
    ])
    private let queue = DispatchQueue(label: "winnow.framing-compositor", qos: .userInteractive)

    let sourcePixelBufferAttributes: [String: Any]? = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA],
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    let requiredPixelBufferAttributesForRenderContext: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA],
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async {
            autoreleasepool {
                do {
                    request.finish(withComposedVideoFrame: try Self.render(request))
                } catch {
                    request.finish(with: error)
                }
            }
        }
    }

    func cancelAllPendingVideoCompositionRequests() {}

    private static func render(_ request: AVAsynchronousVideoCompositionRequest) throws -> CVPixelBuffer {
        let rc = request.renderContext
        guard let out = rc.newPixelBuffer() else { throw ClipsError("No frame buffer for the picture.") }
        let size = rc.size
        let bounds = CGRect(origin: .zero, size: size)
        var image = CIImage(color: .black).cropped(to: bounds)

        if let ins = request.videoCompositionInstruction as? FramedInstruction,
           ins.trackID != kCMPersistentTrackID_Invalid,
           let src = request.sourceFrame(byTrackID: ins.trackID) {
            let raw = CGSize(width: CVPixelBufferGetWidth(src), height: CVPixelBufferGetHeight(src))
            let picture = CIImage(cvPixelBuffer: src)
            // the viewer may ask for a smaller frame than the composition's render size
            let k = CGAffineTransform(scaleX: size.width / max(1, ins.renderSize.width),
                                      y: size.height / max(1, ins.renderSize.height))
            if let bg = ins.background {
                let radius = blurFraction * max(size.width, size.height)
                let back = picture.transformed(by: ciTransform(bg.concatenating(k), raw: raw, renderHeight: size.height))
                    .clampedToExtent()
                    .applyingGaussianBlur(sigma: Double(radius))
                    .applyingFilter("CIColorMatrix", parameters: [
                        "inputRVector": CIVector(x: backgroundLevel, y: 0, z: 0, w: 0),
                        "inputGVector": CIVector(x: 0, y: backgroundLevel, z: 0, w: 0),
                        "inputBVector": CIVector(x: 0, y: 0, z: backgroundLevel, w: 0),
                    ])
                    .cropped(to: bounds)
                image = back.composited(over: image)
            }
            let tf = ins.transform(at: request.compositionTime.seconds)
            let front = picture.transformed(by: ciTransform(tf.concatenating(k), raw: raw, renderHeight: size.height))
            image = front.composited(over: image).cropped(to: bounds)
            CVBufferPropagateAttachments(src, out)
        }
        // a stacked look: each camera inside its part of the frame
        if let ins = request.videoCompositionInstruction as? FramedInstruction, !ins.panels.isEmpty || !ins.fills.isEmpty {
            let kx = size.width / max(1, ins.renderSize.width), ky = size.height / max(1, ins.renderSize.height)
            let k = CGAffineTransform(scaleX: kx, y: ky)
            // render rect (y down) → Core Image rect (y up), on whole pixels so the parts meet without a gap
            func ciRect(_ r: CGRect) -> CGRect {
                let x0 = (r.minX * kx).rounded(), x1 = (r.maxX * kx).rounded()
                let y0 = (r.minY * ky).rounded(), y1 = (r.maxY * ky).rounded()
                return CGRect(x: x0, y: size.height - y1, width: x1 - x0, height: y1 - y0)
            }
            var propagated = false
            for pnl in ins.panels {
                guard let src = request.sourceFrame(byTrackID: pnl.trackID) else { continue }
                let raw = CGSize(width: CVPixelBufferGetWidth(src), height: CVPixelBufferGetHeight(src))
                let picture = CIImage(cvPixelBuffer: src)
                let part = ciRect(pnl.rect)
                if let bg = pnl.background {
                    let radius = blurFraction * max(part.width, part.height)
                    let back = picture.transformed(by: ciTransform(bg.concatenating(k), raw: raw, renderHeight: size.height))
                        .clampedToExtent()
                        .applyingGaussianBlur(sigma: Double(radius))
                        .applyingFilter("CIColorMatrix", parameters: [
                            "inputRVector": CIVector(x: backgroundLevel, y: 0, z: 0, w: 0),
                            "inputGVector": CIVector(x: 0, y: backgroundLevel, z: 0, w: 0),
                            "inputBVector": CIVector(x: 0, y: 0, z: backgroundLevel, w: 0),
                        ])
                        .cropped(to: part)
                    image = back.composited(over: image)
                }
                let front = picture.transformed(by: ciTransform(pnl.transform.concatenating(k), raw: raw, renderHeight: size.height))
                    .cropped(to: part)
                image = front.composited(over: image).cropped(to: bounds)
                if !propagated { CVBufferPropagateAttachments(src, out); propagated = true }
            }
            for f in ins.fills {
                image = CIImage(color: CIColor(cgColor: f.color)).cropped(to: ciRect(f.rect)).composited(over: image).cropped(to: bounds)
            }
        }
        // captions and popups (rendered as their own track) on top
        if let ins = request.videoCompositionInstruction as? FramedInstruction, ins.overlayTrackID != kCMPersistentTrackID_Invalid,
           let ov = request.sourceFrame(byTrackID: ins.overlayTrackID) {
            let k = CGAffineTransform(scaleX: size.width / CGFloat(max(1, CVPixelBufferGetWidth(ov))),
                                      y: size.height / CGFloat(max(1, CVPixelBufferGetHeight(ov))))
            image = CIImage(cvPixelBuffer: ov).transformed(by: k).composited(over: image).cropped(to: bounds)
        }
        context.render(image, to: out, bounds: bounds, colorSpace: nil)
        return out
    }

    /// AVFoundation transforms work with y pointing down; Core Image's y points up. Flip in and out.
    static func ciTransform(_ t: CGAffineTransform, raw: CGSize, renderHeight: CGFloat) -> CGAffineTransform {
        let flipIn = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: raw.height)
        let flipOut = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: renderHeight)
        return flipIn.concatenating(t).concatenating(flipOut)
    }
}
