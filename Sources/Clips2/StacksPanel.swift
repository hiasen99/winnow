import SwiftUI
import AppKit

// MARK: - Stacked looks pop-over (from the camera buttons)

/// Make and change stacked looks: which camera is on top, where they meet, the line between them.
struct StacksPopover: View {
    @ObservedObject var model: ProjectModel

    var body: some View {
        let p = model.project
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Stacked looks").font(.headline)
                    Spacer()
                    Button { model.addStack() } label: { Label("New look", systemImage: "plus") }
                        .controlSize(.small)
                        .disabled(p.videoIndices.count < 2)
                        .help("Another stacked look (A over B, then B over A, …)")
                }
                Text("Two cameras at once, one above the other. Make as many versions as you like. Each one gets a button next to the cameras, and you pick it for a stretch just like A or B.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if p.videoIndices.count < 2 {
                    Text("This project has one camera. Add a second one to stack them.")
                        .font(.callout).foregroundStyle(.secondary)
                } else if p.stackList.isEmpty {
                    Button { model.addStack() } label: {
                        Label("Make \(p.angles[p.videoIndices[0]].shortName) over \(p.angles[p.videoIndices[1]].shortName)", systemImage: "rectangle.split.1x2")
                    }
                }
                ForEach(Array(p.stackList.enumerated()), id: \.element.id) { k, s in
                    StackRow(model: model, stack: s, code: Project.stackCode(k), number: k + 1)
                }
            }
            .padding(14)
        }
        .frame(width: 350)
        .frame(maxHeight: 560)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct StackRow: View {
    @ObservedObject var model: ProjectModel
    let stack: CameraStack
    let code: Int
    let number: Int

    static let lines: [(String, Double)] = [("None", 0), ("Thin", 0.004), ("Thick", 0.012)]

    var body: some View {
        let p = model.project
        let valid = p.stack(code: code) != nil
        let key = p.videoIndices.count + number
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                StackDiagram(project: p, stack: stack).frame(width: 40, height: 70)
                VStack(alignment: .leading, spacing: 6) {
                    cameraPicker("Top", stack.top) { v in
                        model.changeStack(stack.id) { s in if s.bottom == v { s.bottom = s.top }; s.top = v }
                    }
                    cameraPicker("Bottom", stack.bottom) { v in
                        model.changeStack(stack.id) { s in if s.top == v { s.top = s.bottom }; s.bottom = v }
                    }
                }
                VStack(spacing: 6) {
                    Button { model.swapStack(stack.id) } label: { Image(systemName: "arrow.up.arrow.down") }
                        .help("Swap top and bottom")
                    Button { model.removeStack(stack.id) } label: { Image(systemName: "trash") }
                        .help("Remove this look. Where it's used, the camera goes back to automatic.")
                }
                .buttonStyle(.borderless)
            }
            HStack(spacing: 6) {
                Text("Seam").font(.caption).foregroundStyle(.secondary).frame(width: 40, alignment: .leading)
                Slider(value: Binding(get: { stack.seam }, set: { v in
                    model.changeStack(stack.id, live: true) { $0.split = abs(v - 0.5) < 0.012 ? nil : (v * 100).rounded() / 100 }
                }), in: CameraStack.splitRange)
                .controlSize(.small)
                Text(abs(stack.seam - 0.5) < 0.001 ? "halfway" : "\(Int((stack.seam * 100).rounded()))% down")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
            }
            .help("Where the two pictures meet. Drag up to give the bottom camera more room.")
            HStack(spacing: 6) {
                Text("Line").font(.caption).foregroundStyle(.secondary).frame(width: 40, alignment: .leading)
                Picker("", selection: Binding(get: { Self.lines.min(by: { abs($0.1 - stack.lineThickness) < abs($1.1 - stack.lineThickness) })?.1 ?? 0 },
                                              set: { v in model.changeStack(stack.id) { $0.line = v > 0 ? v : nil } })) {
                    ForEach(0..<Self.lines.count, id: \.self) { i in Text(Self.lines[i].0).tag(Self.lines[i].1) }
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                if stack.lineThickness > 0 {
                    ColorPicker("", selection: Binding(get: { stack.lineRGBA.color },
                                                       set: { c in model.changeStack(stack.id, live: true) { $0.lineColor = RGBA(c) } }),
                                supportsOpacity: false)
                        .labelsHidden().frame(width: 40)
                }
            }
            .help("A line between the two pictures")
            HStack {
                if valid {
                    Button("Use at the Playhead") { model.cutTo(angle: code) }
                        .controlSize(.small)
                        .help(model.selectedClip == nil ? "Watch the full recording in this look" : "Cut to this look at the playhead, or for the selected stretch (\(key <= 9 ? "key \(key)" : "no key"))")
                    if key <= 9 { Text("key \(key)").font(.caption).foregroundStyle(.secondary) }
                } else {
                    Label("Pick two different cameras", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder func cameraPicker(_ title: String, _ value: Int, set: @escaping (Int) -> Void) -> some View {
        let p = model.project
        HStack(spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
            Picker("", selection: Binding(get: { value }, set: set)) {
                ForEach(p.videoIndices, id: \.self) { i in Text(p.angles[i].name).tag(i) }
            }
            .labelsHidden().controlSize(.small).frame(maxWidth: 150)
        }
    }
}

/// A little picture of a stacked look: the two cameras' colours and letters, the seam where it is, and the line.
struct StackDiagram: View {
    let project: Project
    let stack: CameraStack

    var body: some View {
        Canvas { ctx, size in
            let r = CGRect(origin: .zero, size: size)
            let parts = stack.panels(render: size)
            for (rect, cam) in [(parts.top, stack.top), (parts.bottom, stack.bottom)] {
                let col = project.angles.indices.contains(cam) ? angleColors[cam % angleColors.count] : .gray
                ctx.fill(Path(rect), with: .color(col.opacity(0.35)))
                let name = project.angles.indices.contains(cam) ? project.angles[cam].shortName : "?"
                ctx.draw(Text(name).font(.system(size: 12, weight: .bold)).foregroundColor(col), at: CGPoint(x: rect.midX, y: rect.midY))
            }
            if let l = parts.line { ctx.fill(Path(l), with: .color(stack.lineRGBA.color)) }
            else { ctx.fill(Path(CGRect(x: 0, y: parts.top.maxY - 0.5, width: size.width, height: 1)), with: .color(.primary.opacity(0.5))) }
            ctx.stroke(Path(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 3), with: .color(.primary.opacity(0.35)), lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
    }
}

/// Two small boxes, one above the other, in the cameras' colours.
struct StackGlyph: View {
    let colors: [Color]
    var body: some View {
        VStack(spacing: 1) {
            RoundedRectangle(cornerRadius: 1.5).fill(colors.first ?? .gray)
            RoundedRectangle(cornerRadius: 1.5).fill(colors.count > 1 ? colors[1] : (colors.first ?? .gray))
        }
    }
}
