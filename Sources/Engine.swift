import Foundation
import Photos
import UniformTypeIdentifiers

struct Receipt: Sendable {
    var output: Int64 = 0
    var input: Int64 = 0
    var written = 0
    var notes: [String] = []
}

struct Stats: Sendable {
    var total = 0, exported = 0, skipped = 0, failed = 0
    var input: Int64 = 0, output: Int64 = 0
    var issues = [String]()
    var done: Int { exported + skipped + failed }
    var stopped = false
    var message: String?
}

actor Gate {
    private var paused = false
    func pause(_ value: Bool) { paused = value }
    func wait() async throws {
        while paused { try await Task.sleep(for: .milliseconds(200)) }
        try Task.checkCancellation()
    }
}

private struct Part {
    enum Mode { case copy, compress, editedImage, editedVideo }
    let resource: PHAssetResource
    let mode: Mode
    let stem: String
}

private final class MemoryPressure: @unchecked Sendable {
    private let lock = NSLock()
    private var limited = false
    private let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal,.warning,.critical], queue: .global())
    init() {
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.limited = !self.source.data.contains(.normal) }
        }
        source.resume()
    }
    deinit { source.cancel() }
    var high: Bool { lock.withLock { limited } }
}

struct Engine: Sendable {
    private let pressure = MemoryPressure()
    let settings: Settings
    let store: Store
    let gate: Gate
    let staging: URL
    let note: ProgressNote
    let update: @Sendable (Stats) -> Void

    private func parts(_ item: Item) throws -> [Part] {
        let asset = item.asset
        var files = sourceFiles(asset)
        guard !files.isEmpty else { throw Problem("No original resource available.") }
        let live = item.kind == .live
        let edited = settings.preset != .original && asset.hasAdjustments
        if live && (!files.contains(where: { $0.type == .pairedVideo }) || !files.contains(where: { $0.type == .photo })) {
            throw Problem("Live Photo pair incomplete in Photos.")
        }
        if live && edited {
            files += PHAssetResource.assetResources(for: asset).filter { $0.type == .fullSizePairedVideo }
        }
        let common = String((item.name as NSString).deletingPathExtension.prefix(36)) + "-" + hashString(item.id).prefix(8)
        let special = live || item.kind == .special || asset.playbackStyle == .imageAnimated
        var result = [Part]()
        for r in files {
            let stem = live ? common : ((r.filename ?? item.name) as NSString).deletingPathExtension
            if settings.preset == .original || special || r.type == .alternatePhoto || r.type == .audio {
                result.append(Part(resource: r, mode: .copy, stem: stem + (r.type == .fullSizePairedVideo ? "-edited" : "")))
                if edited && r.type == .photo {
                    result.append(Part(resource: r, mode: .editedImage, stem: stem + "-edited"))
                }
            } else {
                result.append(Part(resource: r, mode: edited ? (r.type == .video ? .editedVideo : .editedImage) : .compress, stem: stem))
            }
        }
        return result
    }

    private func prepare(_ item: Item, _ part: Part, _ dir: URL, _ progress: @escaping ProgressNote) async throws -> (URL, String?) {
        let r = part.resource
        let preset = settings.preset
        let network = settings.network
        let fileExt = r.filename ?? ""
        let suffix = (fileExt as NSString).pathExtension
        var url = dir.appendingPathComponent("source").appendingPathExtension(suffix.isEmpty ? r.contentType.preferredFilenameExtension ?? "bin" : safeName(suffix))
        var orientation: CGImagePropertyOrientation?
        switch part.mode {
        case .copy, .compress:
            try await Reader.original(r, to: url, network: network, note: progress)
            if part.mode == .copy { return (url,nil) }
        case .editedImage:
            (url,orientation) = try await Reader.currentImage(item.asset, in: dir, network: network, note: progress)
        case .editedVideo:
            let session = try await Reader.currentVideo(item.asset, network: network, preset: preset, note: progress)
            let file = dir.appendingPathComponent(preset == .compatible ? "current.mp4" : "current.mov")
            try await Media.render(session, to: file, preset: preset, note: progress)
            return (file,nil)
        }
        try Task.checkCancellation()
        do {
            let converted: URL
            if r.type == .video {
                converted = try await Media.movie(url, preset: preset, note: progress)
            } else {
                converted = try autoreleasepool {
                    try Media.image(url, preset: preset, screenshot: item.kind == .screenshot, orientation: orientation)
                }
            }
            return (converted,nil)
        } catch {
            try Task.checkCancellation()
            return (url, "Kept source after encoder error: \(error.localizedDescription)")
        }
    }

    private func process(_ item: Item) async throws -> Receipt {
        let folder = settings.layout.folder(item.asset.creationDate, item.kind)
        let progress: ProgressNote = { text in note("\(item.name)  ·  \(text)") }
        var result = Receipt()
        let all = try parts(item)
        for (i,part) in all.enumerated() {
            try await gate.wait()
            let r = part.resource
            let id = "\(item.id)|\(item.revision)|\(settings.preset.rawValue)|\(part.mode)|\(r.type.rawValue)|\(i)"
            if settings.skip, try await store.existing(folder,id) != nil { continue }
            for attempt in 0...1 {
                let dir = staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
                do {
                    try store.destination.check()
                    try checkSpace(staging, needed: Int64(r.dataSize ?? 0))
                    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
                    defer { try? fm.removeItem(at: dir) }
                    progress(attempt == 0 ? "Reading" : "Retrying")
                    let (file, warning) = try await prepare(item,part,dir,progress)
                    try Task.checkCancellation()
                    let type = UTType(filenameExtension: file.pathExtension) ?? r.contentType
                    try await Media.validate(file, type: type)
                    let size = try await store.publish(file, folder: folder, id: id, stem: part.stem, date: item.asset.creationDate)
                    if let warning { result.notes.append("\(item.name) · \(warning)") }
                    result.written += 1
                    result.output += size
                    if part.mode != .editedImage || all.count == 1 { result.input += Int64(r.dataSize ?? Int(size)) }
                    break
                } catch {
                    try Task.checkCancellation()
                    let e = error as NSError
                    if error is DestinationError { throw error }
                    if e.domain == NSCocoaErrorDomain && [NSFileWriteOutOfSpaceError,NSFileWriteNoPermissionError,NSFileWriteVolumeReadOnlyError].contains(e.code) {
                        throw DestinationError(e.localizedDescription)
                    }
                    try store.destination.check()
                    if attempt == 1 { throw error }
                    try await Task.sleep(for: .seconds(1))
                }
            }
        }
        return result
    }

    private var concurrency: Int {
        let process = ProcessInfo.processInfo
        if pressure.high || process.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue || process.isLowPowerModeEnabled { return 1 }
        return process.physicalMemory <= 8 * 1024 * 1024 * 1024 ? 2 : 3
    }

    func run(_ items: [Item]) async -> Stats {
        var stats = Stats(total: items.count)
        var large = items.filter(\.heavy).reversed().makeIterator()
        var small = items.filter { !$0.heavy }.reversed().makeIterator()
        var heavy = 0, light = 0
        var lastUpdate = Date()
        await withTaskGroup(of: (Item, Result<Receipt,Error>).self) { group in
            func submit(_ item: Item) {
                group.addTask {
                    do { return (item, .success(try await process(item))) }
                    catch { return (item, .failure(error)) }
                }
            }
            while true {
                if !Task.isCancelled && !stats.stopped {
                    if heavy == 0, let item = large.next() { heavy += 1; submit(item) }
                    while light < concurrency, let item = small.next() { light += 1; submit(item) }
                }
                guard let (item,receipt) = await group.next() else { break }
                if item.heavy { heavy -= 1 } else { light -= 1 }
                switch receipt {
                case .success(let r):
                    if r.written == 0 { stats.skipped += 1 } else { stats.exported += 1 }
                    stats.output += r.output
                    stats.input += r.input
                    stats.issues += r.notes
                case .failure(let error):
                    if error is CancellationError { stats.stopped = true }
                    else {
                        stats.failed += 1
                        stats.issues.append("\(item.name) · \(item.id) · \(error.localizedDescription)")
                        if error is DestinationError {
                            stats.message = error.localizedDescription
                            stats.stopped = true
                            group.cancelAll()
                        }
                    }
                }
                if stats.done % 20 == 0 || stats.done <= 20 || stats.done == stats.total || Date().timeIntervalSince(lastUpdate) >= 0.4 {
                    update(stats)
                    lastUpdate = Date()
                }
            }
        }
        if Task.isCancelled { stats.stopped = true }
        return stats
    }
}
