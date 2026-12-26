import SwiftUI
import Photos

@MainActor final class Model: ObservableObject {
    @Published var settings = Settings() {
        didSet {
            if settings.album != oldValue.album { selectAlbum() }
            else if settings.dated != oldValue.dated || settings.start != oldValue.start ||
                        settings.end != oldValue.end || settings.hidden != oldValue.hidden ||
                        settings.shared != oldValue.shared { filter() }
            else if settings.kinds != oldValue.kinds || settings.preset != oldValue.preset { summarize() }
        }
    }
    @Published var destination: URL? {
        didSet { UserDefaults.standard.set(destination, forKey: "destination") }
    }
    @Published var counts: [Kind:Int] = [:]
    @Published var albums: [Album] = []
    @Published var selected = 0
    @Published var sizes = ""
    @Published var scanned = false
    @Published var limited = false
    @Published var busy = false
    @Published var exporting = false
    @Published var paused = false
    @Published var cancelling = false
    @Published var activity = ""
    @Published var stats: Stats?
    @Published var error: String?
    @Published var started = Date()
    private var pauseTime = Date()
    private var library = Library()
    private var available: [Item] = []
    private var work: Task<Void,Never>?
    private var gate = Gate()

    init() {
        destination = UserDefaults.standard.url(forKey: "destination")
        settings.preset = Preset(rawValue: UserDefaults.standard.string(forKey: "preset") ?? "") ?? .high
        settings.layout = Layout(rawValue: UserDefaults.standard.string(forKey: "layout") ?? "") ?? .month
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Choose folder"
        panel.message = "Files will go in a Photos Export subfolder. For Google Drive, choose the correct account’s My Drive folder."
        panel.directoryURL = destination
        if panel.runModal() == .OK, let url = panel.url {
            do { _ = try Destination(url); destination = url; stats = nil }
            catch { self.error = error.localizedDescription }
        }
    }

    func scan() {
        guard !busy else { return }
        busy = true
        stats = nil
        activity = "Requesting Photos access…"
        work = Task {
            defer { finish() }
            do {
                let result = try await Library.scan { text in Task { @MainActor in self.activity = text } }
                try Task.checkCancellation()
                library = result
                albums = result.albums
                limited = result.limited
                scanned = true
                settings.album = ""
                filter()
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func selectAlbum() {
        let id = settings.album
        if id.isEmpty || library.memberships[id] != nil { filter(); return }
        busy = true
        activity = "Reading album…"
        work = Task {
            defer { finish() }
            do {
                let ids = try await Library.members(id)
                try Task.checkCancellation()
                library.memberships = [id:ids]
                filter()
            } catch {
                settings.album = ""
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func filter() {
        available = library.filtered(settings)
        counts = Dictionary(grouping: available, by: \.kind).mapValues(\.count)
        summarize()
    }

    private func summarize() {
        let items = available.filter { settings.kinds.contains($0.kind) }
        selected = items.count
        let known = items.compactMap(\.size)
        let original = known.reduce(0,+)
        let fraction: Double
        switch settings.preset {
        case .original: fraction = 1
        case .high: fraction = 0.85
        case .balanced: fraction = 0.65
        case .small: fraction = 0.45
        case .compatible: fraction = 1
        }
        let protected = items.filter { [.special,.live,.screenshot].contains($0.kind) }.compactMap(\.size).reduce(0,+)
        let estimate = protected + Int64(Double(original - protected) * fraction)
        sizes = known.isEmpty ? "Size unavailable" : "\(bytes(original)) source   →   ~\(bytes(estimate)) estimated" +
            (known.count < selected ? "  + \(selected - known.count) unknown" : "")
    }

    func start(trial: Bool) {
        guard !busy, let destination, selected > 0 else { return }
        var items = available.filter { settings.kinds.contains($0.kind) }
        if trial { items = sample(items) }
        let options = settings
        UserDefaults.standard.set(options.preset.rawValue, forKey: "preset")
        UserDefaults.standard.set(options.layout.rawValue, forKey: "layout")
        busy = true
        exporting = true
        gate = Gate()
        started = Date()
        activity = "Checking destination…"
        stats = Stats(total: items.count)
        work = Task {
            let token = ProcessInfo.processInfo.beginActivity(options: [.userInitiated,.idleSystemSleepDisabled], reason: "Exporting media")
            defer { ProcessInfo.processInfo.endActivity(token); finish() }
            do {
                let dest = try Destination(destination)
                let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                    .appendingPathComponent("Photos Exporter", isDirectory: true)
                let store = try Store(dest,database: support.appendingPathComponent("history.sqlite"))
                let scratch = try Scratch()
                defer { scratch.finish() }
                let engine = Engine(settings: options, store: store, gate: gate, staging: scratch.url,
                    note: { text in Task { @MainActor in if self.exporting { self.activity = text } } },
                    update: { value in Task { @MainActor in if self.exporting { self.stats = value } } })
                let final = await engine.run(items)
                stats = final
                if let message = final.message { self.error = message }
            } catch { self.error = error.localizedDescription; stats = nil }
        }
    }

    private func finish() {
        exporting = false
        busy = false
        cancelling = false
        paused = false
        work = nil
    }

    func pause() {
        paused.toggle()
        if paused { pauseTime = Date() }
        else { started.addTimeInterval(Date().timeIntervalSince(pauseTime)) }
        let value = paused
        Task { await gate.pause(value) }
    }

    func cancel() { cancelling = true; work?.cancel() }

    func report() {
        guard let stats else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Export issues.txt"
        if panel.runModal() == .OK, let path = panel.url {
            do { try stats.issues.joined(separator: "\n").write(to: path, atomically: true, encoding: .utf8) }
            catch { self.error = error.localizedDescription }
        }
    }
}
