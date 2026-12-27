import Foundation
import Photos
import UniformTypeIdentifiers

struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum Kind: String, CaseIterable, Sendable, Codable {
    case photo = "Photos", video = "Videos", screenshot = "Screenshots"
    case recording = "Screen recordings", live = "Live Photos", special = "RAW & other"
    var icon: String {
        switch self {
        case .photo: return "photo"
        case .video: return "video"
        case .screenshot: return "rectangle.dashed"
        case .recording: return "record.circle"
        case .live: return "livephoto"
        case .special: return "square.stack.3d.up"
        }
    }
}

enum Preset: String, CaseIterable, Sendable {
    case high = "High quality", balanced = "Balanced", small = "Maximum savings"
    case compatible = "Compatibility", original = "Original"
    var quality: Double { self == .small ? 0.7 : self == .balanced ? 0.8 : 0.9 }
    var detail: String {
        switch self {
        case .high: return "HEIC 90% · HEVC at full size"
        case .balanced: return "HEIC 80% · HEVC up to 1080p"
        case .small: return "HEIC 70% up to 2048 px · HEVC up to 720p"
        case .compatible: return "JPEG 90% · H.264 in MP4"
        case .original: return "Unmodified source files without edits"
        }
    }
}

enum Layout: String, CaseIterable, Sendable {
    case month = "Year / Month", type = "Media type / Year / Month", flat = "One folder"
    func folder(_ date: Date?, _ kind: Kind) -> String {
        if self == .flat { return "" }
        let prefix = self == .type ? kind.rawValue + "/" : ""
        guard let date else { return prefix + "Undated" }
        let parts = Calendar(identifier: .gregorian).dateComponents([.year,.month], from: date)
        return prefix + String(format: "%04d/%02d", parts.year!, parts.month!)
    }
}

struct Settings: Sendable {
    var kinds = Set(Kind.allCases)
    var album = ""
    var dated = false
    var start = Calendar.current.date(byAdding: .year, value: -1, to: Date())!
    var end = Date()
    var hidden = false, shared = false, network = true, skip = true
    var preset = Preset.high
    var performance = Performance.balanced
    var layout = Layout.month
}

struct Item: Sendable {
    let asset: PHAsset
    let kind: Kind
    let name: String
    let size: Int64?
    var id: String { asset.localIdentifier }
    var revision: String { String(asset.modificationDate?.timeIntervalSince1970 ?? 0) }
    var heavy: Bool { asset.mediaType == .video || kind == .live }
}

struct Album: Identifiable, Sendable {
    let id: String
    let title: String
    let shared: Bool
}

func sourceFiles(_ asset: PHAsset) -> [PHAssetResource] {
    PHAssetResource.assetResources(for: asset).filter {
        [.photo, .video, .audio, .alternatePhoto, .pairedVideo].contains($0.type)
    }
}

struct Library: Sendable {
    var items = [Item]()
    var albums = [Album]()
    var memberships = [String: Set<String>]()
    var limited = false
    var reused = 0

    static func scan(progress: @escaping @Sendable (String) -> Void) async throws -> Library {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw Problem("Allow Photos access in System Settings → Privacy & Security → Photos, then scan again.")
        }
        var library = Library()
        library.limited = status == .limited
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.includeHiddenAssets = true
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared, .typeiTunesSynced]
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let assets = PHAsset.fetchAssets(with: options)
        let url = URL.cachesDirectory.appendingPathComponent("local.rsahani.PhotosExporter/scan-v1.plist")
        var cache = ScanCache(url)
        var next = [String:ScanEntry]()
        for i in 0..<assets.count {
            try Task.checkCancellation()
            if i % 250 == 0 { progress("Reading library · \(i.formatted()) of \(assets.count.formatted())") }
            autoreleasepool {
                let a = assets.object(at: i)
                if !a.isHidden, let entry = cache.lookup(a.localIdentifier,revision:a.modificationDate) {
                    library.items.append(Item(asset:a,kind:entry.kind,name:entry.name,size:entry.size))
                    next[a.localIdentifier] = entry
                    library.reused += 1
                    return
                }
                let files = sourceFiles(a)
                let kind: Kind
                if a.mediaType == .video {
                    kind = a.mediaSubtypes.contains(.videoScreenRecording) ? .recording : .video
                } else if a.mediaSubtypes.contains(.photoLive) || files.contains(where: { $0.type == .pairedVideo }) {
                    kind = .live
                } else if a.mediaSubtypes.contains(.photoScreenshot) {
                    kind = .screenshot
                } else if a.mediaType != .image || files.contains(where: { $0.contentType.conforms(to: .rawImage) }) {
                    kind = .special
                } else { kind = .photo }
                let sizes = files.compactMap { $0.dataSize }
                let total = sizes.count == files.count && !sizes.isEmpty ? Int64(sizes.reduce(0,+)) : nil
                let name = files.first?.filename ?? "Media"
                library.items.append(Item(asset:a,kind:kind,name:name,size:total))
                if !a.isHidden, let revision = a.modificationDate, let total {
                    next[a.localIdentifier] = ScanEntry(revision:revision,kind:kind,name:name,size:total)
                }
            }
        }
        try Task.checkCancellation()
        if library.reused != next.count || library.reused != cache.entries.count {
            cache.entries = next
            cache.save()
        }
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        for i in 0..<albums.count {
            let a = albums.object(at: i)
            library.albums.append(Album(id: a.localIdentifier, title: a.localizedTitle ?? "Untitled", shared: a.assetCollectionSubtype == .albumCloudShared))
        }
        library.albums.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        return library
    }

    static func members(_ id: String) async throws -> Set<String> {
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else {
            throw Problem("Album unavailable. Scan the library again.")
        }
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.includeHiddenAssets = true
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared, .typeiTunesSynced]
        let list = PHAsset.fetchAssets(in: album, options: options)
        return Set((0..<list.count).map { list.object(at: $0).localIdentifier })
    }

    func filtered(_ s: Settings) -> [Item] {
        let cal = Calendar.current
        let from = cal.startOfDay(for: s.start)
        let until = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: s.end))!
        return items.filter { item in
            let a = item.asset
            guard s.hidden || !a.isHidden, s.shared || !a.sourceType.contains(.typeCloudShared),
                  s.album.isEmpty || memberships[s.album]?.contains(item.id) == true else { return false }
            if !s.dated { return true }
            guard let date = a.creationDate else { return false }
            return date >= from && date < until
        }
    }
}

func sample<T: ExportItem>(_ items: [T]) -> [T] {
    guard items.count > 20 else { return items }
    var groups = Dictionary(grouping: items, by: \.kind)
    var result = [T]()
    while result.count < 20 {
        for kind in Kind.allCases where result.count < 20 {
            if let next = groups[kind]?.popLast() { result.append(next) }
        }
    }
    return result
}

func bytes(_ size: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
}

struct ScanEntry: Codable {
    let revision: Date
    let kind: Kind
    let name: String
    let size: Int64
}

struct ScanCache {
    let url: URL
    var entries: [String:ScanEntry] = [:]

    init(_ url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url),
           let saved = try? PropertyListDecoder().decode([String:ScanEntry].self,from:data) {
            entries = saved
        }
    }

    func lookup(_ id: String, revision: Date?) -> ScanEntry? {
        guard let entry = entries[id], entry.revision == revision else { return nil }
        return entry
    }

    func save() {
        do {
            try fm.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try PropertyListEncoder().encode(entries).write(to:url,options:.atomic)
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
        } catch { /* An unavailable cache must never block scanning. */ }
    }
}
