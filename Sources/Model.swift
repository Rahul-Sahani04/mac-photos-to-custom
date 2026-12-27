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
    @Published var snapshot = Snapshot()
    @Published var elapsed: TimeInterval = 0
    @Published var reused = 0
    @Published var trialRun = false
    @Published var showIssues = false
    @Published var showCleanup = false
    @Published private(set) var cleanup: Cleanup?
    @Published private(set) var removedCount = 0
    private var started = Date()
    private var runID = UUID()
    private var runItems = [Item]()
    private var pauseTime = Date()
    private var library = Library()
    private var available: [Item] = []
    private var work: Task<Void,Never>?
    private var gate = Gate()

    init() {
        destination = UserDefaults.standard.url(forKey: "destination")
        settings.performance = Performance(rawValue: UserDefaults.standard.string(forKey:"performance") ?? "") ?? .balanced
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

    func scan(review: Bool = false) {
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
                reused = result.reused
                albums = result.albums
                limited = result.limited
                scanned = true
                settings.album = ""
                filter()
                if review { try await loadPreviousExports() }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    func reviewPreviousExports() {
        guard !busy else { return }
        if !scanned { scan(review:true); return }
        busy = true
        work = Task {
            defer { finish() }
            do { try await loadPreviousExports() }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func loadPreviousExports() async throws {
        guard let destination else { throw Problem("Choose the folder used for your export.") }
        let items = available.filter { settings.kinds.contains($0.kind) }
        let store = try Store(Destination(destination),database:Store.historyURL,readOnly:true)
        let result = try await Engine.previousExports(items,settings:settings,store:store) { count in
            await MainActor.run {
                self.activity = "Checking export history · \(count.formatted()) of \(items.count.formatted())"
            }
        }
        try Task.checkCancellation()
        guard !result.items.isEmpty else {
            throw Problem("No complete exports matched. Check the folder, compression preset, folder layout and filters used for your backup.")
        }
        cleanup = result
        showCleanup = true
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

    func back() {
        guard !busy else { return }
        stats = nil
        runItems = []
        cleanup = nil
        removedCount = 0
    }

    func didRemove(_ ids: Set<String>) {
        removedCount += ids.count
        library.items.removeAll { ids.contains($0.id) }
        runItems.removeAll { ids.contains($0.id) }
        cleanup?.items.removeAll { ids.contains($0.id) }
        if cleanup?.items.isEmpty == true { cleanup = nil }
        filter()
    }

    func retryFailed() {
        guard let stats, !busy, !stats.failedIDs.isEmpty else { return }
        let failed = runItems.filter { stats.failedIDs.contains($0.id) }
        start(trial:false,retry:failed)
    }

    func start(trial: Bool, retry: [Item]? = nil) {
        guard !busy, let destination, selected > 0 else { return }
        var items = retry ?? available.filter { settings.kinds.contains($0.kind) }
        if trial { items = sample(items) }
        guard !items.isEmpty else { return }
        var options = settings
        if retry != nil { options.skip = true }
        trialRun = trial
        cleanup = nil
        removedCount = 0
        runItems = items
        let id = UUID()
        runID = id
        elapsed = 0
        snapshot = Snapshot()
        let monitor = Monitor(options.performance)
        UserDefaults.standard.set(options.performance.rawValue,forKey:"performance")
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
                let store = try Store(dest,database:Store.historyURL)
                let scratch = try Scratch()
                defer { scratch.finish() }
                let engine = Engine(monitor:monitor, settings:options, store:store, gate:gate, staging:scratch.url,
                    update: { value in Task { @MainActor in
                        if self.exporting && self.runID == id { self.stats = value }
                    } })
                let ticker = Task {
                    var status = "Checking"
                    var tick = 0
                    while !Task.isCancelled && exporting && runID == id {
                        if tick % 10 == 0 {
                            status = await Self.health(dest)
                            guard !Task.isCancelled && exporting && runID == id else { break }
                        }
                        snapshot = monitor.snapshot(destination:status)
                        if !paused { elapsed = Date().timeIntervalSince(started) }
                        tick += 1
                        try? await Task.sleep(for:.milliseconds(400))
                    }
                }
                let (final, outputs) = await engine.run(items)
                ticker.cancel()
                snapshot = monitor.snapshot(destination:final.message == nil ? await Self.health(dest) : "Check folder")
                elapsed = (paused ? pauseTime : Date()).timeIntervalSince(started)
                stats = final
                if !final.stopped, final.remaining == 0, !outputs.isEmpty {
                    cleanup = Cleanup(destination:dest,preset:options.preset,
                                      items:items.filter { outputs[$0.id] != nil },outputs:outputs)
                }
                if let message = final.message { self.error = message }
            } catch { self.error = error.localizedDescription; stats = nil }
        }
    }

    private nonisolated static func health(_ destination: Destination) async -> String {
        do { try destination.check(); return "Writable" }
        catch { return "Unavailable" }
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
        let current = gate
        Task { await current.pause(value) }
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
