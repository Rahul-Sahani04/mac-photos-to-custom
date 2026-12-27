import Foundation
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import Photos

typealias ProgressNote = @Sendable (String) -> Void

enum Media {
    static func validate(_ url: URL, type: UTType, checkingOlderCopy: Bool = false) async throws {
        _ = try length(url)
        let ext = url.pathExtension.lowercased()
        let image = type.conforms(to: .image) || ["jpeg","jpg","heic","heif","gif","png","tif","tiff","webp","avif"].contains(ext)
        let movie = type.conforms(to: .movie) || ["mov","mp4","m4v","avi","3gp"].contains(ext)
        if image, checkingOlderCopy || !type.conforms(to: .rawImage) {
            try autoreleasepool {
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0,
                      CGImageSourceGetStatus(src) == .statusComplete,
                      CGImageSourceCopyPropertiesAtIndex(src, 0, nil) != nil else { throw Problem("Unreadable image") }
                if checkingOlderCopy {
                    let options: [CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,
                                                   kCGImageSourceThumbnailMaxPixelSize:256,
                                                   kCGImageSourceShouldCacheImmediately:true]
                    guard CGImageSourceCreateThumbnailAtIndex(src,0,options as CFDictionary) != nil else {
                        throw Problem("Cannot decode image.")
                    }
                }
            }
        } else if movie || type.conforms(to: .audio) {
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: movie ? .video : .audio)
            guard !tracks.isEmpty, try await asset.load(.duration).seconds > 0 else { throw Problem("Unreadable movie or audio") }
        } else if checkingOlderCopy { throw Problem("Unknown backup format.") }
    }

    static func image(_ input: URL, preset: Preset, screenshot: Bool, orientation: CGImagePropertyOrientation? = nil) throws -> URL {
        guard preset != .original, let source = CGImageSourceCreateWithURL(input as CFURL, nil),
              CGImageSourceGetCount(source) == 1, let uti = CGImageSourceGetType(source),
              UTType(uti as String)?.conforms(to: .rawImage) != true,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return input }
        // Avoid discarding depth, gain maps and transparent pixels in a lossy still.
        if [kCGImageAuxiliaryDataTypeHDRGainMap, kCGImageAuxiliaryDataTypeDepth, kCGImageAuxiliaryDataTypeDisparity].contains(where: {
            CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, $0) != nil
        }) { return input }
        let type = uti as String
        let png = screenshot || (props[kCGImagePropertyHasAlpha] as? Bool == true)
        let out: UTType = png ? .png : (preset == .compatible ? .jpeg : .heic)
        if (png && type == UTType.png.identifier) || (type == UTType.heic.identifier && preset == .high) || (type == UTType.jpeg.identifier && preset == .compatible) { return input }
        let dest = input.deletingLastPathComponent().appendingPathComponent("converted." + (out.preferredFilenameExtension ?? (png ? "png" : (preset == .compatible ? "jpg" : "heic"))))
        guard let writer = CGImageDestinationCreateWithURL(dest as CFURL, out.identifier as CFString, 1, nil) else {
            throw Problem("Image encoder unavailable.")
        }
        var options: [CFString:Any] = [kCGImageDestinationLossyCompressionQuality:preset.quality]
        if let orientation { options[kCGImagePropertyOrientation] = orientation.rawValue }
        if preset == .small && !png { options[kCGImageDestinationImageMaxPixelSize] = 2048 }
        CGImageDestinationAddImageFromSource(writer, source, 0, options as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw Problem("Image compression failed.") }
        if preset != .compatible || png {
            if try length(dest) >= length(input) { return input }
        }
        return dest
    }

    static func session(_ asset: AVAsset, preset: Preset) throws -> AVAssetExportSession {
        guard let s = AVAssetExportSession(asset: asset, presetName: videoPreset(preset)) else {
            throw Problem("Video encoder unavailable.")
        }
        return s
    }

    static func videoPreset(_ preset: Preset) -> String {
        preset == .compatible ? AVAssetExportPresetHighestQuality : AVAssetExportPresetHEVCHighestQuality
    }

    static func render(_ session: AVAssetExportSession, to url: URL, preset: Preset, note: @escaping ProgressNote) async throws {
        let asset = session.asset
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Problem("Missing video track.") }
        let duration = try await asset.load(.duration)
        let cap: CGFloat = preset == .small ? 720 : (preset == .balanced ? 1080 : 0)
        if cap > 0 {
            let size = try await track.load(.naturalSize)
            let matrix = try await track.load(.preferredTransform)
            let box = CGRect(origin: .zero, size: size).applying(matrix).standardized
            let scale = min(cap / min(box.width,box.height), cap * 16 / 9 / max(box.width,box.height))
            if scale < 1 {
                // Keep any PhotoKit layer instructions (crops, filters, slow motion) intact.
                if session.videoComposition != nil {
                    let rendered = url.deletingLastPathComponent().appendingPathComponent("edited.mov")
                    try await render(session, to: rendered, preset: .high, note: note)
                    let next = try Self.session(AVURLAsset(url: rendered), preset: preset)
                    guard next.videoComposition == nil else { throw Problem("Cannot scale this video composition.") }
                    try await render(next, to: url, preset: preset, note: note)
                    return
                }
                var config = try await AVVideoComposition.Configuration(for: asset)
                config.renderSize = CGSize(width: floor(box.width * scale / 2) * 2, height: floor(box.height * scale / 2) * 2)
                let transform = matrix.concatenating(CGAffineTransform(translationX: -box.minX, y: -box.minY))
                    .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                var layer = AVVideoCompositionLayerInstruction.Configuration(assetTrack: track)
                layer.setTransform(transform, at: .zero)
                let instruction = AVVideoCompositionInstruction.Configuration(layerInstructions: [AVVideoCompositionLayerInstruction(configuration: layer)], timeRange: CMTimeRange(start: .zero, duration: duration))
                config.instructions = [AVVideoCompositionInstruction(configuration: instruction)]
                session.videoComposition = AVVideoComposition(configuration: config)
            }
        }
        let monitor = Task {
            for await state in session.states(updateInterval: 0.5) {
                if Task.isCancelled { return }
                if case .exporting(let progress) = state { note("Encoding · \(Int(progress.fractionCompleted * 100))%") }
            }
        }
        defer { monitor.cancel() }
        try await session.export(to: url, as: preset == .compatible ? .mp4 : .mov)
        let result = AVURLAsset(url: url)
        let actual = try await result.load(.duration).seconds
        let expected = session.timeRange.duration.isNumeric ? session.timeRange.duration.seconds : duration.seconds
        guard actual > 0, abs(expected - actual) < max(0.5,expected * 0.01) else { throw Problem("Exported video duration mismatch.") }
        if try await !asset.loadTracks(withMediaType: .audio).isEmpty,
           try await result.loadTracks(withMediaType: .audio).isEmpty { throw Problem("Exported video is missing audio.") }
    }

    static func movie(_ input: URL, preset: Preset, note: @escaping ProgressNote) async throws -> URL {
        if preset == .original { return input }
        let asset = AVURLAsset(url: input)
        if let track = try await asset.loadTracks(withMediaType: .video).first,
           let format = try await track.load(.formatDescriptions).first {
            let codec = CMFormatDescriptionGetMediaSubType(format)
            if preset == .high && codec == kCMVideoCodecType_HEVC { return input }
            if preset == .compatible && codec == kCMVideoCodecType_H264 && input.pathExtension.lowercased() == "mp4" { return input }
        }
        let out = input.deletingLastPathComponent().appendingPathComponent(preset == .compatible ? "converted.mp4" : "converted.mov")
        try await render(session(asset, preset: preset), to: out, preset: preset, note: note)
        if preset != .compatible, try length(out) >= length(input) { return input }
        return out
    }
}

// PhotoKit can deliver callbacks from different queues. Consume only the
// first final result and never resume a suspended worker a second time.
final class FinalCallback<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) { pending = continuation }

    func finish(_ result: () throws -> Value) {
        let continuation = lock.withLock {
            defer { pending = nil }
            return pending
        }
        guard let continuation else { return }
        continuation.resume(with: Result(catching: result))
    }
}

enum Reader {
    static func original(_ r: PHAssetResource, to url: URL, network: Bool, note: @escaping ProgressNote) async throws {
        let o = PHAssetResourceRequestOptions()
        o.isNetworkAccessAllowed = network
        o.progressHandler = { value in note("Downloading · \(Int(value * 100))%") }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void,Error>) in
            let callback = FinalCallback(continuation)
            PHAssetResourceManager.default().writeData(for: r, toFile: url, options: o) { error in
                callback.finish { if let error { throw error } }
            }
        }
        if let expected = r.dataSize, try length(url) != Int64(expected) { throw Problem("Incomplete source file.") }
    }

    static func currentImage(_ asset: PHAsset, in dir: URL, network: Bool, note: @escaping ProgressNote) async throws -> (URL,CGImagePropertyOrientation) {
        let o = PHImageRequestOptions()
        o.version = .current
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = network
        o.progressHandler = { value,_,_,_ in note("Downloading · \(Int(value * 100))%") }
        return try await withCheckedThrowingContinuation { continuation in
            let callback = FinalCallback(continuation)
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: o) { data, uti, orientation, info in
                if info?[PHImageResultIsDegradedKey] as? Bool == true { return }
                callback.finish {
                    guard let data, let uti, let ext = UTType(uti)?.preferredFilenameExtension else {
                        if !network && info?[PHImageResultIsInCloudKey] as? Bool == true { throw CloudNeeded() }
                        throw info?[PHImageErrorKey] as? Error ?? Problem("Edited photo unavailable. Check iCloud access.")
                    }
                    let url = dir.appendingPathComponent("edited." + ext)
                    try data.write(to: url)
                    return (url,orientation)
                }
            }
        }
    }

    static func currentVideo(_ asset: PHAsset, network: Bool, preset: Preset, note: @escaping ProgressNote) async throws -> AVAssetExportSession {
        let o = PHVideoRequestOptions()
        o.version = .current
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = network
        o.progressHandler = { value,_,_,_ in note("Downloading · \(Int(value * 100))%") }
        return try await withCheckedThrowingContinuation { continuation in
            let callback = FinalCallback(continuation)
            PHImageManager.default().requestExportSession(forVideo: asset, options: o, exportPreset: Media.videoPreset(preset)) { session,info in
                callback.finish {
                    guard let session else {
                        if !network && info?[PHImageResultIsInCloudKey] as? Bool == true { throw CloudNeeded() }
                        throw info?[PHImageErrorKey] as? Error ?? Problem("Edited video unavailable. Check iCloud access.")
                    }
                    return session
                }
            }
        }
    }
}
