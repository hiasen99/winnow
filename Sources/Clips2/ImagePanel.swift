import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - In the clip settings

/// What's drawn over the clip's picture: pictures and follow popups. Add one at the playhead, or pick one to edit.
struct OverlaysTile: View {
    @ObservedObject var model: ProjectModel
    let clip: Clip

    var body: some View {
        let pops = clip.popups ?? [], imgs = clip.images ?? []
        var parts: [String] = []
        if !imgs.isEmpty { parts.append("\(imgs.count) picture\(imgs.count == 1 ? "" : "s")") }
        if !pops.isEmpty { parts.append("\(pops.count) popup\(pops.count == 1 ? "" : "s")") }
        return InspectorTile(title: "Overlays", icon: "square.2.layers.3d.top.filled",
                             tint: parts.isEmpty ? .secondary : Brand.green,
                             detail: parts.isEmpty ? "none yet" : parts.joined(separator: " · ")) {
            Menu {
                Section("Add at the playhead") {
                    Button { model.chooseImageToAdd() } label: { Label("Picture…", systemImage: "photo") }
                    Button { model.addPopup(.circle) } label: { Label("Follow popup (circle)", systemImage: PopupKind.circle.icon) }
                    Button { model.addPopup(.bar) } label: { Label("Subscribe bar (YouTube)", systemImage: PopupKind.bar.icon) }
                }
                if !imgs.isEmpty {
                    Section("Pictures") {
                        ForEach(imgs) { o in
                            let sp = model.imageSpan(o)
                            Button("\(o.label)  \(fmtTime(sp.start, frac: true))–\(fmtTime(sp.end, frac: true))") {
                                model.selectImage(o.id, show: true)
                            }
                        }
                    }
                }
                if !pops.isEmpty {
                    Section("Popups") {
                        ForEach(pops) { p in
                            let sp = model.popupSpan(p)
                            Button("\(Popups.words(p, Popups.brand(for: p, project: model.project)).before)  \(fmtTime(sp.start, frac: true))–\(fmtTime(sp.end, frac: true))") {
                                model.selectPopup(p.id, show: true)
                            }
                        }
                    }
                }
                Divider()
                Button("Brands…") { model.showBrands = true }
            } label: { Text(parts.isEmpty ? "Add" : "Overlays") }
            .help("Lay a picture over the clip (the sound keeps playing under it), or add a popup asking people to follow or subscribe. You can also drop a picture file on the window.")
        }
    }
}

// MARK: - The picture's settings (right column)

struct ImagePanel: View {
    @ObservedObject var model: ProjectModel
    @ObservedObject var engine: PlayerEngine

    var body: some View {
        if let c = model.selectedClip, let o = model.image(model.selectedImage) {
            let sp = model.imageSpan(o)
            VStack(spacing: 0) {
                HStack {
                    Image(systemName: "photo").foregroundStyle(Brand.green)
                    Text("Picture").font(.title3.weight(.semibold))
                    Spacer()
                    Button("Done") { model.selectImage(nil) }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(16)
                Divider()
                Form {
                    Section {
                        HStack(spacing: 10) {
                            if let t = ImageOverlays.thumb(o.path) {
                                Image(decorative: t, scale: 1).resizable().aspectRatio(contentMode: .fit)
                                    .frame(width: 64, height: 48)
                                    .background(Color.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 4))
                            } else {
                                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).frame(width: 64, height: 48)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(o.label).lineLimit(1).truncationMode(.middle)
                                if let px = ImageOverlays.pixelSize(o.path) {
                                    Text("\(Int(px.width)) × \(Int(px.height))").font(.caption).foregroundStyle(.secondary)
                                } else {
                                    Text("The picture file is missing.").font(.caption).foregroundStyle(.orange)
                                }
                            }
                            Spacer()
                            Button("Replace…") { model.replaceImageAsking(o.id) }.controlSize(.small)
                        }
                        .dropDestination(for: URL.self) { urls, _ in
                            if let u = urls.first(where: ImageOverlays.isPicture) { model.replaceImage(o.id, with: u); return true }
                            return false
                        }
                        Picker("Shows as", selection: Binding(get: { o.mode }, set: { v in model.updateImage(o.id) { $0.fit = v == .fill ? nil : v } })) {
                            ForEach(ImageFit.allCases) { f in Text(f.label).tag(f) }
                        }
                        .pickerStyle(.segmented)
                        Text(modeNote(o.mode)).font(.caption).foregroundStyle(.secondary)
                    }
                    Section("Timing") {
                        HStack {
                            Text("Shows \(fmtTime(sp.start, frac: true))–\(fmtTime(sp.end, frac: true))").monospacedDigit()
                            Spacer()
                            Button { model.setImageStart(o.id, out: sp.start - 0.5) } label: { Image(systemName: "chevron.left") }
                                .help("Half a second earlier")
                            Button { model.setImageStart(o.id, out: sp.start + 0.5) } label: { Image(systemName: "chevron.right") }
                                .help("Half a second later")
                            Button("Start at Playhead") { model.moveImageToPlayhead(o.id) }
                        }
                        .controlSize(.small)
                        let maxLen = max(ImageOverlay.minLength + 0.1, c.outputDuration - sp.start)
                        HStack {
                            Text("Length")
                            Slider(value: Binding(get: { min(o.length, maxLen) }, set: { v in model.updateImage(o.id, live: true) { $0.length = (v * 10).rounded() / 10 } }),
                                   in: ImageOverlay.minLength...maxLen)
                            Text(String(format: "%.1f s", min(o.length, maxLen))).monospacedDigit().frame(width: 48, alignment: .trailing)
                        }
                        HStack {
                            Spacer()
                            Button("Run to the End of the Clip") { model.extendImageToEnd(o.id) }.controlSize(.small)
                        }
                        Text("Drag it on the timeline's picture lane (above the video) to move it, or its ends to change how long it shows. The clip's sound keeps playing under it.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Section("Look") {
                        HStack {
                            Text("Opacity")
                            Slider(value: Binding(get: { o.alpha }, set: { v in model.updateImage(o.id, live: true) { $0.opacity = v >= 0.995 ? nil : (v * 100).rounded() / 100 } }),
                                   in: 0.1...1)
                            Text(String(format: "%.0f%%", o.alpha * 100)).monospacedDigit().frame(width: 48, alignment: .trailing)
                        }
                        HStack {
                            Text("Fade in/out")
                            Slider(value: Binding(get: { o.fadeTime }, set: { v in
                                let r = (v * 20).rounded() / 20
                                model.updateImage(o.id, live: true) { $0.fade = abs(r - 0.25) < 0.001 ? nil : r }
                            }), in: 0...ImageOverlay.maxFade)
                            Text(o.fadeTime < 0.01 ? "cut" : String(format: "%.2f s", o.fadeTime)).monospacedDigit().frame(width: 48, alignment: .trailing)
                        }
                    }
                    if o.mode == .placed {
                        Section("Place") {
                            spots(o)
                            HStack {
                                Text("Size")
                                Slider(value: Binding(get: { o.width }, set: { v in model.updateImage(o.id, live: true) { $0.size = (v * 100).rounded() / 100 } }),
                                       in: ImageOverlay.minSize...ImageOverlay.maxSize)
                                Text(String(format: "%.0f%%", o.width * 100)).monospacedDigit().frame(width: 48, alignment: .trailing)
                                    .help("Width, as a share of the frame's width")
                            }
                            Toggle("Rounded corners", isOn: Binding(get: { o.isRounded }, set: { v in model.updateImage(o.id) { $0.rounded = v ? true : nil } }))
                            Toggle("Soft shadow", isOn: Binding(get: { o.hasShadow }, set: { v in model.updateImage(o.id) { $0.shadow = v ? nil : false } }))
                            Text("Or drag it in the viewer, and pinch over it to resize it.").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        HStack {
                            Button("Duplicate") { model.duplicateImage(o.id) }
                            Spacer()
                            Button("Delete Picture", role: .destructive) { model.removeImage(o.id) }
                        }
                    }
                }
                .formStyle(.grouped)
            }
        }
    }

    func modeNote(_ f: ImageFit) -> String {
        switch f {
        case .fill: return "Covers the whole frame, cropped to the clip's shape."
        case .fit: return "The whole picture, with a blurred copy of it behind."
        case .placed: return "Its own size, anywhere in the frame — over the video."
        }
    }

    /// A 3 × 3 grid of quick spots.
    func spots(_ o: ImageOverlay) -> some View {
        let cur = PopupSpot.allCases.min { a, b in
            hypot(a.xy.0 - o.x, a.xy.1 - o.y) < hypot(b.xy.0 - o.x, b.xy.1 - o.y)
        }
        let near = cur.map { hypot($0.xy.0 - o.x, $0.xy.1 - o.y) < 0.03 } ?? false
        return HStack(alignment: .top) {
            Text("Spot")
            Spacer()
            Grid(horizontalSpacing: 3, verticalSpacing: 3) {
                ForEach(0..<3, id: \.self) { r in
                    GridRow {
                        ForEach(0..<3, id: \.self) { k in
                            let s = PopupSpot.allCases[r * 3 + k]
                            let on = near && s == cur
                            Button { model.placeImage(o.id, at: s) } label: {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(on ? Brand.green : Color.secondary.opacity(0.25))
                                    .frame(width: 26, height: 16)
                            }
                            .buttonStyle(.plain)
                            .help(s.label)
                        }
                    }
                }
            }
        }
    }
}
