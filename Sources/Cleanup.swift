import Foundation
import Photos
import UniformTypeIdentifiers

// A review of complete exports. Never infer successful items from
// counts or from the absence of a failure, since work can be interrupted.
struct Cleanup: Sendable {
    let destination: Destination
    let preset: Preset
    var items: [Item]
    var outputs: [String:[SavedFile]]

    func hasOlderCopy(_ id: String) -> Bool {
        outputs[id]?.contains { $0.checksum == nil } == true
    }

    private func currentAssets(_ items: [Item]) throws -> [String:PHAsset] {
        let access = PHPhotoLibrary.authorizationStatus(for:.readWrite)
        guard access == .authorized || access == .limited else {
            throw Problem("Allow Photos access in System Settings, then review again.")
        }
        var result = [String:PHAsset]()
        for start in stride(from:0,to:items.count,by:500) {
            try Task.checkCancellation()
            let batch = items[start..<min(start + 500,items.count)]
            autoreleasepool {
                let fetched = PHAsset.fetchAssets(withLocalIdentifiers:batch.map(\.id),options:nil)
                for i in 0..<fetched.count {
                    let asset = fetched.object(at:i)
                    guard asset.sourceType == .typeUserLibrary, !asset.isHidden,
                          asset.burstIdentifier == nil, !asset.representsBurst,
                          asset.mediaType == .image || asset.mediaType == .video,
                          asset.canPerform(.delete) else { continue }
                    result[asset.localIdentifier] = asset
                }
            }
        }
        return result
    }

    static func unchanged(_ original: Date?, _ current: Date?) -> Bool {
        original != nil && original == current
    }

    func review() async throws -> [Item] {
        try destination.check()
        let assets = try currentAssets(items)
        return try items.filter { item in
            try Task.checkCancellation()
            guard let asset = assets[item.id], Self.unchanged(item.asset.modificationDate,asset.modificationDate),
                  let files = outputs[item.id], !files.isEmpty else { return false }
            return files.allSatisfy { (try? $0.recordedURL(destination)) != nil }
        }
    }

    // Old records have no export-time checksum. Only after an explicit check,
    // pin the current bytes in memory for this review. Never backfill history
    // with a digest that wasn't taken from the exporter's staging file.
    func checkOlderCopies(_ ids: [String], progress: @Sendable (Int) async -> Void) async throws -> Cleanup {
        var checked = self
        try destination.check()
        for (index,id) in ids.enumerated() {
            try Task.checkCancellation()
            guard let files = outputs[id], hasOlderCopy(id) else { continue }
            var result = [SavedFile]()
            do {
                for file in files {
                    if file.checksum != nil {
                        guard try file.matches(destination,checkContents:true) else { throw Problem("Checksum mismatch.") }
                        result.append(file)
                        continue
                    }
                    let url = try file.recordedURL(destination)
                    let digest = try SavedFile.digest(url)
                    try await Media.validate(url,type:UTType(filenameExtension:url.pathExtension) ?? .data,checkingOlderCopy:true)
                    _ = try file.recordedURL(destination)
                    result.append(SavedFile(folder:file.folder,name:file.name,size:file.size,stamp:file.stamp,checksum:digest))
                }
                checked.outputs[id] = result
            } catch {
                try Task.checkCancellation()
                try destination.check()
                checked.outputs[id] = nil
            }
            if index % 10 == 0 || index + 1 == ids.count { await progress(index + 1) }
        }
        try Task.checkCancellation()
        return checked
    }

    // Compare with the export checksum or the older copy checked during review. Repeat
    // the quick checks after a long read in case a drive or file disappeared.
    func verify(_ ids: [String], progress: @Sendable (Int) async -> Void) async throws {
        guard !ids.isEmpty, Set(ids).count == ids.count else { throw Problem("Review your selection again.") }
        for checkContents in [true,false] {
            try destination.check()
            for (index,id) in ids.enumerated() {
                try Task.checkCancellation()
                guard let files = outputs[id], !files.isEmpty else { throw Problem("Incomplete backup.") }
                for file in files {
                    guard (try? file.matches(destination,checkContents:checkContents)) == true else {
                        try Task.checkCancellation()
                        throw Problem("Couldn’t verify \(file.name). Check your backup and export the item again with skipping off.")
                    }
                }
                if checkContents && (index % 50 == 0 || index + 1 == ids.count) { await progress(index + 1) }
            }
        }
    }

    func remove(_ ids: Set<String>, progress: @Sendable (Int) async -> Void) async throws {
        let selection = items.filter { ids.contains($0.id) }
        guard selection.count == ids.count else { throw Problem("Review your selection again.") }
        try await verify(selection.map(\.id),progress:progress)
        let current = try currentAssets(selection)
        let assets = try selection.map { item in
            guard let asset = current[item.id], Self.unchanged(item.asset.modificationDate,asset.modificationDate) else {
                throw Problem("\(item.name) changed or is unavailable in Photos. Review the selection again.")
            }
            return asset
        }
        try destination.check()
        try Task.checkCancellation()
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets as NSArray)
        }
    }
}
