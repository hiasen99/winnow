import Foundation

struct ProjectSummary: Identifiable, Hashable {
    var id: URL { folder }
    var folder: URL
    var name: String
    var created: Date
    var clips: Int
    var duration: Double
    var stage: Project.Stage
    /// When it was marked done (nil = still in progress). Done projects sit in their own section on the home screen.
    var done: Date? = nil
}

enum Store {
    static var supportDir: URL {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clips 2", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static var projectsDir: URL {
        let u = supportDir.appendingPathComponent("Projects", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static var defaultExportDir: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clips 2", isDirectory: true)
    }
    static var exportDir: URL {
        if let s = UserDefaults.standard.string(forKey: "exportDir"), !s.isEmpty { return URL(fileURLWithPath: s) }
        return defaultExportDir
    }

    static func projectFile(_ folder: URL) -> URL { folder.appendingPathComponent("project.json") }
    static func cacheDir(_ folder: URL) -> URL {
        let u = folder.appendingPathComponent("cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601; return e
    }()
    static let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }()

    static func load(_ folder: URL) throws -> Project {
        try decoder.decode(Project.self, from: Data(contentsOf: projectFile(folder)))
    }

    static func save(_ p: Project, to folder: URL) throws {
        try encoder.encode(p).write(to: projectFile(folder), options: .atomic)
    }

    static func list() -> [ProjectSummary] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: projectsDir, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { d in
            guard let p = try? load(d) else { return nil }
            return ProjectSummary(folder: d, name: p.name, created: p.created, clips: p.clips.count,
                                  duration: p.masterDuration, stage: p.stage, done: doneDate(d))
        }.sorted { $0.created > $1.created }
    }

    // "Done" is a small marker file beside project.json, holding the date. It isn't part of the project itself,
    // so marking one never rewrites its edits, and Undo inside an open project can't change it.
    static func doneFile(_ folder: URL) -> URL { folder.appendingPathComponent("done") }
    static func doneDate(_ folder: URL) -> Date? {
        guard let d = try? Data(contentsOf: doneFile(folder)) else { return nil }
        let s = String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return ISO8601DateFormatter().date(from: s) ?? .distantPast
    }
    @discardableResult
    static func setDone(_ folder: URL, _ done: Bool) -> Bool {
        let f = doneFile(folder)
        if done == FileManager.default.fileExists(atPath: f.path) { return true }
        do {
            if done { try Data(ISO8601DateFormatter().string(from: Date()).utf8).write(to: f, options: .atomic) }
            else { try FileManager.default.removeItem(at: f) }
            return true
        } catch { return false }
    }

    static let videoExts: Set<String> = ["mov", "mp4", "m4v", "mxf", "avi", "mts"]
    static let audioExts: Set<String> = ["wav", "aif", "aiff", "m4a", "mp3", "caf", "flac", "aac"]

    static func create(name: String, files: [URL]) throws -> URL {
        let videos = files.filter { videoExts.contains($0.pathExtension.lowercased()) }.prefix(4)
        let audios = files.filter { audioExts.contains($0.pathExtension.lowercased()) }.prefix(4)
        guard !videos.isEmpty else { throw ClipsError("Add at least one video file (.mov or .mp4).") }
        let folder = projectsDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let letters = ["A", "B", "C", "D"]
        var sources = videos.enumerated().map { i, u in AngleSource(name: "Angle \(letters[i])", path: u.path) }
        sources += audios.enumerated().map { i, u in AngleSource(name: "Mic \(i + 1)", path: u.path, isVideo: false) }
        var p = Project(name: name, angles: sources)
        p.language = UserDefaults.standard.string(forKey: "language") ?? "en-US"
        if let st = defaultCaptionStyle { p.captionStyle = st }
        // the brand new projects start with (its caption / thumbnail look win over the default caption preset)
        if let b = BrandStore.defaultBrand {
            p.brandID = b.id
            if let st = b.captionStyle { p.captionStyle = st }
            if let ts = b.thumbnailStyle { p.thumbnailStyle = ts }
        }
        try save(p, to: folder)
        return folder
    }

    // MARK: Caption presets (shared by all projects)

    struct PresetFile: Codable {
        var presets: [CaptionPreset] = []
        var defaultName: String? = nil
    }
    static var presetsURL: URL { supportDir.appendingPathComponent("caption-presets.json") }
    static func loadPresets() -> PresetFile {
        guard let d = try? Data(contentsOf: presetsURL), let f = try? decoder.decode(PresetFile.self, from: d) else { return PresetFile() }
        return f
    }
    static func savePresets(_ f: PresetFile) {
        try? encoder.encode(f).write(to: presetsURL, options: .atomic)
    }
    static var defaultCaptionStyle: CaptionStyle? {
        let f = loadPresets()
        guard let n = f.defaultName else { return nil }
        return f.presets.first { $0.name == n }?.style
    }

    @discardableResult
    static func delete(_ folder: URL) -> Bool {
        (try? FileManager.default.trashItem(at: folder, resultingItemURL: nil)) != nil
    }

    // envelopes are small: keep them for re-running speaker detection.
    // "env2-N.bin" = made by the exact decoder (1.11+). An old "env-N.bin" alone came from
    // AVAssetReader's drifting 16 kHz resampler and gets remade once (ProjectModel.refreshOldEnvelopes).
    static func saveEnvelope(_ env: [Float], folder: URL, angle: Int) {
        let d = env.withUnsafeBufferPointer { Data(buffer: $0) }
        let dir = cacheDir(folder)
        try? d.write(to: dir.appendingPathComponent("env2-\(angle).bin"))
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("env-\(angle).bin"))
    }
    static func loadEnvelope(folder: URL, angle: Int) -> [Float]? {
        let dir = cacheDir(folder)
        guard let d = (try? Data(contentsOf: dir.appendingPathComponent("env2-\(angle).bin")))
                ?? (try? Data(contentsOf: dir.appendingPathComponent("env-\(angle).bin"))) else { return nil }
        return d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
    /// True when this angle's envelope is only the old, drifting kind.
    static func envelopeIsOld(folder: URL, angle: Int) -> Bool {
        let dir = cacheDir(folder), fm = FileManager.default
        return !fm.fileExists(atPath: dir.appendingPathComponent("env2-\(angle).bin").path)
            && fm.fileExists(atPath: dir.appendingPathComponent("env-\(angle).bin").path)
    }
}
