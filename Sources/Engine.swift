import Foundation
import Photos
import UniformTypeIdentifiers

struct Receipt: Sendable {
    var output: Int64 = 0
    var input: Int64 = 0
    var written = 0
    var notes: [String] = []
    var files: [SavedFile] = []
}

struct Stats: Sendable {
    var total = 0, exported = 0, skipped = 0, failed = 0
    var input: Int64 = 0, output: Int64 = 0
    var issues = [String]()
    var failedIDs = Set<String>()
    var waitingCloud = 0
    var remaining: Int { max(0,total - done) }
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

    func key(_ item: Item, preset: Preset, index: Int) -> String {
        "\(item.id)|\(item.revision)|\(preset.rawValue)|\(mode)|\(resource.type.rawValue)|\(index)"
    }
}

struct CloudNeeded: Error {
    var index = 0
    var receipt = Receipt()
}

struct Engine: Sendable {
    private let processors = Processors()
    let monitor: Monitor
    let settings: Settings
    let store: Store
    let gate: Gate
    let staging: URL
    let update: @Sendable (Stats) -> Void

    private static func parts(_ item: Item, preset: Preset) throws -> [Part] {
        let asset = item.asset
        var files = sourceFiles(asset)
        // An audio track or RAW alternate alone isn't a complete backup.
        guard !files.isEmpty,
              asset.mediaType != .image || files.contains(where: { $0.type == .photo }),
              asset.mediaType != .video || files.contains(where: { $0.type == .video }) else {
            throw Problem("No primary media resource available.")
        }
        let live = item.kind == .live || asset.mediaSubtypes.contains(.photoLive) || files.contains { $0.type == .pairedVideo }
        let edited = preset != .original && asset.hasAdjustments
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
            if preset == .original || special || r.type == .alternatePhoto || r.type == .audio {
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

    // Use the exporter's exact component list and keys, including edits and Live Photo pairs.
    static func previousExports(_ items: [Item], settings: Settings, store: Store,
                                progress: @Sendable (Int) async -> Void) async throws -> Cleanup {
        var outputs = [String:[SavedFile]]()
        for (index,item) in items.enumerated() {
            try Task.checkCancellation()
            if index % 50 == 0 { await progress(index) }
            guard item.asset.modificationDate != nil, !item.asset.isHidden,
                  item.asset.sourceType == .typeUserLibrary else { continue }
            let keys = autoreleasepool {
                (try? parts(item,preset:settings.preset))?.enumerated().map {
                    $0.element.key(item,preset:settings.preset,index:$0.offset)
                }
            }
            guard let keys else { continue }
            let folder = settings.layout.folder(item.asset.creationDate,item.kind)
            outputs[item.id] = try await store.completedFiles(folder,ids:keys)
        }
        try store.destination.check()
        return Cleanup(destination:store.destination,preset:settings.preset,
                       items:items.filter { outputs[$0.id] != nil },outputs:outputs)
    }

    private func prepare(_ item: Item, _ part: Part, _ dir: URL, network: Bool, _ progress: @escaping ProgressNote) async throws -> (URL, String?) {
        let r = part.resource
        let preset = settings.preset
        monitor.stage(item,network ? .cloud : .reading)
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
            monitor.stage(item,.waiting)
            try await processors.withSlot(heavy:true, monitor:monitor) {
                monitor.stage(item,.encoding)
                try await Media.render(session, to: file, preset: preset, note: progress)
            }
            return (file,nil)
        }
        try Task.checkCancellation()
        do {
            monitor.stage(item,.waiting)
            let converted = try await processors.withSlot(heavy:item.heavy, monitor:monitor) { [url,orientation] in
                monitor.stage(item,.encoding)
                if item.asset.mediaType == .video {
                    return try await Media.movie(url, preset:preset, note:progress)
                }
                return try autoreleasepool {
                    try Media.image(url, preset:preset, screenshot:item.kind == .screenshot, orientation:orientation)
                }
            }
            return (converted,nil)
        } catch {
            try Task.checkCancellation()
            return (url, "Kept source after encoder error: \(error.localizedDescription)")
        }
    }

    private func process(_ item: Item, resume: CloudNeeded? = nil) async throws -> Receipt {
        let folder = settings.layout.folder(item.asset.creationDate, item.kind)
        let progress: ProgressNote = { text in monitor.progress(item.id,text) }
        defer { monitor.done(item.id) }
        var result = resume?.receipt ?? Receipt()
        let all = try Self.parts(item,preset:settings.preset)
        for (i,part) in all.enumerated() where i >= (resume?.index ?? 0) {
            try await gate.wait()
            let r = part.resource
            let id = part.key(item,preset:settings.preset,index:i)
            if settings.skip, let existing = try await store.existing(folder,id) {
                result.files.append(existing)
                continue
            }
            for attempt in 0...1 {
                let dir = staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
                do {
                    try store.destination.check()
                    try checkSpace(staging, needed: Int64(r.dataSize ?? 0))
                    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
                    defer { try? fm.removeItem(at: dir) }
                    let (file, warning) = try await prepare(item,part,dir,network:resume != nil,progress)
                    try Task.checkCancellation()
                    let type = UTType(filenameExtension: file.pathExtension) ?? r.contentType
                    try await Media.validate(file, type: type)
                    monitor.stage(item,.saving)
                    let saved = try await store.publish(file, folder: folder, id: id, stem: part.stem, date: item.asset.creationDate)
                    result.files.append(saved)
                    let size = saved.size
                    monitor.saved(size,original:part.mode == .editedImage && all.count > 1 ? 0 : r.dataSize)
                    monitor.retry(item.id,false)
                    if let warning { result.notes.append("\(item.name) · \(warning)") }
                    result.written += 1
                    result.output += size
                    if part.mode != .editedImage || all.count == 1 { result.input += Int64(r.dataSize ?? Int(size)) }
                    break
                } catch {
                    try Task.checkCancellation()
                    let e = error as NSError
                    if settings.network && resume == nil && (error is CloudNeeded || (e.domain == PHPhotosErrorDomain && e.code == PHPhotosError.Code.networkAccessRequired.rawValue)) {
                        throw CloudNeeded(index:i,receipt:result)
                    }
                    if error is DestinationError { throw error }
                    if e.domain == NSCocoaErrorDomain && [NSFileWriteOutOfSpaceError,NSFileWriteNoPermissionError,NSFileWriteVolumeReadOnlyError].contains(e.code) {
                        throw DestinationError(e.localizedDescription)
                    }
                    try store.destination.check()
                    if attempt == 1 { throw error }
                    monitor.stage(item,.waiting,"Retrying")
                    monitor.retry(item.id,true)
                    try await Task.sleep(for: .seconds(1))
                }
            }
        }
        guard result.files.count == all.count else { throw Problem("Incomplete export.") }
        if !item.heavy && result.written > 0 && resume == nil { monitor.completedImage() }
        return result
    }

    func run(_ items: [Item]) async -> (Stats, [String:[SavedFile]]) {
        let queue = ExportQueue(items, limit: { monitor.limit }, update: update)
        let final = await queue.run(downloads:settings.network ? settings.performance.downloads : 0,
                               priority:settings.performance == .low ? .utility : .userInitiated,
                               cloud: { try await process($0,resume:$1) }) { try await process($0) }
        return (final, await queue.completed)
    }

}

protocol ExportItem: Sendable {
    var name: String { get }
    var id: String { get }
    var heavy: Bool { get }
    var kind: Kind { get }
}

extension Item: ExportItem {}

// The queue owns a fixed set of workers. Join every worker before the caller
// closes history or removes staging, including on cancellation and disk errors.
actor ExportQueue<Job: ExportItem> {
    private var large: [Job]
    private var small: [Job]
    private var deferred = [(Job,CloudNeeded)]()
    private var producers = 0
    private var stats: Stats
    private(set) var completed = [String:[SavedFile]]()
    private let limit: @Sendable () -> Int
    private let update: @Sendable (Stats) -> Void
    private var workers: [Task<Void,Never>] = []

    init(_ items: [Job], limit: @escaping @Sendable () -> Int, update: @escaping @Sendable (Stats) -> Void) {
        large = items.filter(\.heavy).reversed()
        small = items.filter { !$0.heavy }.reversed()
        stats = Stats(total: items.count)
        self.limit = limit
        self.update = update
    }

    typealias Operation = @Sendable (Job) async throws -> Receipt

    typealias Download = @Sendable (Job, CloudNeeded) async throws -> Receipt

    func run(downloads: Int = 0, priority: TaskPriority = .userInitiated,
             cloud: Download? = nil, _ operation: @escaping Operation) async -> Stats {
        // Each local worker can hand an iCloud-only component to a download
        // worker without repeating earlier parts of the same Live Photo.
        let lanes = (large.isEmpty ? [] : [0]) + (0..<min(small.count,4)).map { $0 + 1 }
        producers = lanes.count
        let download = downloads > 0 ? cloud : nil
        for lane in lanes {
            workers.append(Task(priority:priority) { await drain(lane,operation,download) })
        }
        if cloud != nil {
            for index in 0..<downloads {
                workers.append(Task(priority:priority) { await drain(-1-index,operation,cloud) })
            }
        }
        // Sample queue state even when the last video takes minutes.
        let ticker = Task {
            while !Task.isCancelled {
                update(stats)
                try? await Task.sleep(for:.milliseconds(350))
            }
        }
        let active = workers
        await withTaskCancellationHandler {
            for worker in active { await worker.value }
        } onCancel: {
            for worker in active { worker.cancel() }
        }
        ticker.cancel()
        await ticker.value
        workers.removeAll()
        if Task.isCancelled { stats.stopped = true }
        update(stats)
        return stats
    }

    private func drain(_ lane: Int, _ operation: Operation, _ cloud: Download?) async {
        defer { if lane >= 0 { producers -= 1 } }
        while !stats.stopped && !Task.isCancelled {
            if lane > 0 && small.isEmpty { return }
            if lane < 0 && producers == 0 && deferred.isEmpty { return }
            if (lane > 1 && lane > limit()) || (lane < -1 && limit() == 1) || (lane < 0 && deferred.isEmpty) {
                try? await Task.sleep(for: .milliseconds(80))
                continue
            }
            let job: Job
            let resume: CloudNeeded?
            if lane < 0 {
                guard let pending = deferred.popLast() else { return }
                (job,resume) = pending
                stats.waitingCloud = deferred.count
            } else {
                guard let next = lane == 0 ? large.popLast() : small.popLast() else { return }
                job = next
                resume = nil
            }
            do {
                let r: Receipt
                if let resume, let cloud { r = try await cloud(job,resume) }
                else { r = try await operation(job) }
                if !r.files.isEmpty { completed[job.id] = r.files }
                if r.written == 0 { stats.skipped += 1 } else { stats.exported += 1 }
                stats.output += r.output
                stats.input += r.input
                stats.issues += r.notes
            } catch let needed as CloudNeeded where lane >= 0 && cloud != nil {
                deferred.append((job,needed))
                stats.waitingCloud = deferred.count
            } catch {
                if Task.isCancelled { return }
                stats.failedIDs.insert(job.id)
                stats.failed += 1
                stats.issues.append("\(job.name) · \(job.id) · \(error.localizedDescription)")
                if error is DestinationError {
                    stats.message = error.localizedDescription
                    stats.stopped = true
                    for worker in workers { worker.cancel() }
                }
            }

        }
    }
}
