import Foundation
import CoreGraphics
import SwiftUI

// MARK: - Stacked looks (two cameras at once, one above the other)

/// A "stacked" look: two of the project's cameras on screen together, one above the other.
/// It's picked like a camera (Auto / A / B / A/B …): in camera switches and shots it appears as a camera
/// number from `CameraStack.firstCode` up (100 = the project's first stacked look).
struct CameraStack: Codable, Hashable, Identifiable {
    var id: UUID = UUID()
    /// Camera shown in the top part / bottom part (index into `Project.angles`).
    var top: Int
    var bottom: Int
    /// Where the two pictures meet, as a fraction of the frame height (nil = halfway).
    var split: Double? = nil
    /// A line between them: thickness as a fraction of the frame height (nil or 0 = none), and its colour (nil = black).
    var line: Double? = nil
    var lineColor: RGBA? = nil

    init(top: Int, bottom: Int) { self.top = top; self.bottom = bottom }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        top = try c.decodeIfPresent(Int.self, forKey: .top) ?? 0
        bottom = try c.decodeIfPresent(Int.self, forKey: .bottom) ?? 1
        split = try c.decodeIfPresent(Double.self, forKey: .split)
        line = try c.decodeIfPresent(Double.self, forKey: .line)
        lineColor = try c.decodeIfPresent(RGBA.self, forKey: .lineColor)
    }

    /// Camera numbers from here up are stacked looks (real sources never get near it: at most 4 cameras + 4 mics).
    static let firstCode = 100
    static func isCode(_ a: Int) -> Bool { a >= firstCode }

    static let splitRange: ClosedRange<Double> = 0.3...0.7
    var seam: Double { min(Self.splitRange.upperBound, max(Self.splitRange.lowerBound, split ?? 0.5)) }
    var lineThickness: Double { max(0, min(0.03, line ?? 0)) }
    var lineRGBA: RGBA { lineColor ?? .black }
    var cameras: [Int] { [top, bottom] }

    /// The two parts of a frame (render pixels, y down) and the line between them, if there is one.
    func panels(render: CGSize) -> (top: CGRect, bottom: CGRect, line: CGRect?) {
        let W = render.width, H = render.height
        let seamY = (H * CGFloat(seam)).rounded()
        let lh = (H * CGFloat(lineThickness) / 2).rounded() * 2
        let a = max(2, seamY - lh / 2), b = min(H - 2, seamY + lh / 2)
        let top = CGRect(x: 0, y: 0, width: W, height: a)
        let bottom = CGRect(x: 0, y: b, width: W, height: H - b)
        return (top, bottom, lh >= 1 ? CGRect(x: 0, y: a, width: W, height: b - a) : nil)
    }
    func panelSize(render: CGSize, top isTop: Bool) -> CGSize {
        let p = panels(render: render)
        return (isTop ? p.top : p.bottom).size
    }
}

/// How one stacked look is framed in a clip: each camera's place in its part of the frame, and the caption height.
struct StackFraming: Codable, Hashable {
    var stack: UUID
    /// nil = made from the camera's own framing in this clip (its left / right position, not zoomed)
    var top: Framing? = nil
    var bottom: Framing? = nil
    /// Caption height while this look is on screen (nil = on the seam)
    var captionY: Double? = nil
}

extension Project {
    var stackList: [CameraStack] { stacks ?? [] }
    static func stackCode(_ k: Int) -> Int { CameraStack.firstCode + k }

    /// The stacked look a camera number stands for (nil = a real camera, or a look that no longer works).
    func stack(code a: Int) -> CameraStack? {
        guard CameraStack.isCode(a) else { return nil }
        let k = a - CameraStack.firstCode
        guard let list = stacks, list.indices.contains(k) else { return nil }
        let s = list[k]
        guard s.top != s.bottom, angles.indices.contains(s.top), angles.indices.contains(s.bottom),
              angles[s.top].isVideo, angles[s.bottom].isVideo else { return nil }
        return s
    }
    func stackCode(id: UUID) -> Int? {
        stackList.firstIndex { $0.id == id }.map { Project.stackCode($0) }
    }
    /// Stacked looks that can be used (both cameras still there), as camera numbers.
    var stackCodes: [Int] { stackList.indices.map { Project.stackCode($0) }.filter { stack(code: $0) != nil } }
    /// Every camera choice: the real cameras, then the stacked looks.
    var cameraCodes: [Int] { videoIndices + stackCodes }

    /// The real cameras a camera number shows (two for a stacked look).
    func cameras(of a: Int) -> [Int] {
        if let s = stack(code: a) { return s.cameras }
        return angles.indices.contains(a) ? [a] : []
    }
    /// "A", "B", "A/B" (top first).
    func cameraName(_ a: Int) -> String {
        if let s = stack(code: a) { return angles[s.top].shortName + "/" + angles[s.bottom].shortName }
        if CameraStack.isCode(a) { return "stack?" }
        return angles.indices.contains(a) ? angles[a].shortName : "?"
    }
    /// "Angle A", "A over B".
    func cameraLongName(_ a: Int) -> String {
        if let s = stack(code: a) { return angles[s.top].shortName + " over " + angles[s.bottom].shortName }
        if CameraStack.isCode(a) { return "a removed stacked look" }
        return angles.indices.contains(a) ? angles[a].name : "?"
    }
}

extension Clip {
    func stackFramingIndex(_ id: UUID) -> Int? { stackFraming?.firstIndex { $0.stack == id } }
    /// A part of a stacked look as it's framed in this clip.
    func stackPartFraming(_ s: CameraStack, top isTop: Bool) -> Framing {
        if let k = stackFramingIndex(s.id), let f = isTop ? stackFraming?[k].top : stackFraming?[k].bottom { return f }
        let cam = framing(for: isTop ? s.top : s.bottom)
        return Framing(x: cam.x, y: cam.y, zoom: 1)
    }
    func stackPartIsOwn(_ s: CameraStack, top isTop: Bool) -> Bool {
        guard let k = stackFramingIndex(s.id) else { return false }
        return (isTop ? stackFraming?[k].top : stackFraming?[k].bottom) != nil
    }
    /// Caption height while the look is showing (nil = on the seam).
    func stackCaptionY(_ s: CameraStack) -> Double {
        stackFramingIndex(s.id).flatMap { stackFraming?[$0].captionY } ?? s.seam
    }
    mutating func changeStackFraming(_ id: UUID, _ change: (inout StackFraming) -> Void) {
        var list = stackFraming ?? []
        if let k = list.firstIndex(where: { $0.stack == id }) { change(&list[k]) }
        else { var f = StackFraming(stack: id); change(&f); list.append(f) }
        list.removeAll { $0.top == nil && $0.bottom == nil && $0.captionY == nil }
        stackFraming = list.isEmpty ? nil : list
    }
}

// MARK: - Editing

@MainActor
extension ProjectModel {

    /// Adds a stacked look: the first pair of cameras (in order) that doesn't have one yet.
    @discardableResult
    func addStack() -> Int? {
        let v = project.videoIndices
        guard v.count >= 2 else { notice = "A stacked look needs two cameras."; return nil }
        var pick = (v[0], v[1])
        outer: for a in v { for b in v where b != a {
            if !project.stackList.contains(where: { $0.top == a && $0.bottom == b }) { pick = (a, b); break outer }
        } }
        edit(rebuild: false) { p in p.stacks = (p.stacks ?? []) + [CameraStack(top: pick.0, bottom: pick.1)] }
        let code = Project.stackCode(project.stackList.count - 1)
        notice = "Made a stacked look: \(project.cameraLongName(code)). Pick it like a camera."
        return code
    }

    func changeStack(_ id: UUID, live: Bool = false, _ change: (inout CameraStack) -> Void) {
        guard let k = project.stackList.firstIndex(where: { $0.id == id }) else { return }
        if live { liveEdit { change(&$0.stacks![k]) }; rebuild() }
        else { edit { change(&$0.stacks![k]) } }
    }
    func swapStack(_ id: UUID) { changeStack(id) { s in let t = s.top; s.top = s.bottom; s.bottom = t } }

    /// Removes a stacked look. Wherever a clip used it, it goes back to automatic; later looks keep working.
    func removeStack(_ id: UUID) {
        guard let k = project.stackList.firstIndex(where: { $0.id == id }) else { return }
        let gone = Project.stackCode(k)
        var used = 0
        edit { p in
            p.stacks?.remove(at: k)
            if p.stacks?.isEmpty == true { p.stacks = nil }
            for c in p.clips.indices {
                var sw = p.clips[c].switches
                for i in sw.indices {
                    guard let a = sw[i].angle, CameraStack.isCode(a) else { continue }
                    if a == gone { sw[i].angle = nil; used += 1 } else if a > gone { sw[i].angle = a - 1 }
                }
                p.clips[c].switches = Clip.tidy(sw)
                p.clips[c].stackFraming?.removeAll { $0.stack == id }
                if p.clips[c].stackFraming?.isEmpty == true { p.clips[c].stackFraming = nil }
            }
        }
        if let a = fullViewAngle, CameraStack.isCode(a) { fullViewAngle = a == gone ? nil : (a > gone ? a - 1 : a) }
        notice = used > 0 ? "Removed the stacked look. The \(used) place\(used == 1 ? "" : "s") it was used went back to automatic." : "Removed the stacked look."
    }

    /// The stacked look on screen at the playhead (in a clip).
    var stackAtPlayhead: CameraStack? { shotAtPlayhead.flatMap { project.stack(code: $0.angle) } }

    /// Size of a part of a stacked look in a clip shape.
    func stackPartRender(_ s: CameraStack, format: ClipFormat, top: Bool) -> CGSize {
        s.panelSize(render: format.renderSize, top: top)
    }

    func setStackPartFraming(_ id: UUID, top: Bool, _ f: Framing?) {
        updateClipLive { c in c.changeStackFraming(id) { if top { $0.top = f } else { $0.bottom = f } } }
    }
    func setStackCaptionY(_ id: UUID, _ y: Double?) {
        updateClipLive { c in c.changeStackFraming(id) { $0.captionY = y } }
    }
    /// Every stacked look used in the selected clip, in the order they first show.
    var stacksInClip: [CameraStack] {
        var seen: [CameraStack] = []
        for pc in tlPieces { if let s = project.stack(code: pc.angle), !seen.contains(where: { $0.id == s.id }) { seen.append(s) } }
        return seen
    }

    /// Dragging in the viewer over a stacked look: which part the mouse went down on (render pixels, y down).
    func noteFramingPress(at pt: CGPoint) {
        guard let c = selectedClip, let s = stackAtPlayhead else { return }
        let r = c.format.renderSize
        stackDragTop = pt.y < r.height * CGFloat(s.seam)
    }

    /// Dragging the picture over a stacked look moves the camera in the part under the mouse.
    func dragStackFraming(_ s: CameraStack, dx: CGFloat, dy: CGFloat, k: CGFloat) {
        guard let c = selectedClip else { return }
        let top = stackDragTop
        let cam = top ? s.top : s.bottom
        guard cam < sources.count, let l = sources[cam] else { return }
        let render = stackPartRender(s, format: c.format, top: top)
        var f = c.stackPartFraming(s, top: top)
        let W = max(1, l.naturalSize.width), H = max(1, l.naturalSize.height)
        let sc = max(render.width / W, render.height / H) * CGFloat(max(0.05, f.zoom))
        let lim = framingLimits(angle: cam, render: render, zoom: f.zoom)
        f.x = min(lim.x.upperBound, max(lim.x.lowerBound, min(lim.x.upperBound, max(lim.x.lowerBound, f.x)) - Double(dx / max(0.0001, k) / (W * sc))))
        f.y = min(lim.y.upperBound, max(lim.y.lowerBound, min(lim.y.upperBound, max(lim.y.lowerBound, f.y)) + Double(dy / max(0.0001, k) / (H * sc))))
        setStackPartFraming(s.id, top: top, f)
    }
    func pinchStackFraming(_ s: CameraStack, _ m: CGFloat) {
        guard let c = selectedClip else { return }
        let top = stackDragTop
        let render = stackPartRender(s, format: c.format, top: top)
        var f = c.stackPartFraming(s, top: top)
        let zr = zoomRange(angle: top ? s.top : s.bottom, render: render)
        let old = f.zoom
        f.zoom = min(zr.upperBound, max(zr.lowerBound, f.zoom * Double(1 + m)))
        if (old - 1) * (f.zoom - 1) < 0 { f.zoom = 1 }
        let lim = framingLimits(angle: top ? s.top : s.bottom, render: render, zoom: f.zoom)
        f.x = min(lim.x.upperBound, max(lim.x.lowerBound, f.x)); f.y = min(lim.y.upperBound, max(lim.y.lowerBound, f.y))
        setStackPartFraming(s.id, top: top, f)
    }
}

// MARK: - Colours

/// A camera number's colour(s): one for a camera, top + bottom for a stacked look.
func cameraColors(_ p: Project, _ a: Int) -> [Color] {
    p.cameras(of: a).map { angleColors[$0 % angleColors.count] }
}
