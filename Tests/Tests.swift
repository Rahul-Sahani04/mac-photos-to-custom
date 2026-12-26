import Foundation
import SQLite3
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

func expect(_ good: Bool, _ why: String) throws {
    if !good { throw Problem(why) }
}

#if GUI_TEST
import SwiftUI
@main struct TestWindow: App {
    class Status: ObservableObject { @Published var value = "Testing the native media pipeline…" }
    @StateObject var status = Status()
    var body: some Scene {
        Window("Exporter Checks", id: "checks") {
            Text(status.value).textSelection(.enabled).padding().frame(minWidth: 620, minHeight: 360).task {
                let resources = Bundle.main.resourceURL!
                let dir = fm.temporaryDirectory.appendingPathComponent("checks-\(UUID())")
                do {
                    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
                    defer { try? fm.removeItem(at: dir) }
                    for file in ["test.jpg","test.png","source.mov"] {
                        try fm.copyItem(at:resources.appendingPathComponent(file),to:dir.appendingPathComponent(file))
                    }
                    try await Tests.run(dir)
                    status.value = Tests.log + "\nAll checks passed."
                } catch { status.value = Tests.log + "\nFailed: \(error)" }
            }
        }
    }
}
#else
@main enum Run { static func main() async { await Tests.main() } }
#endif
enum Tests {
    static var log = ""
    static func record(_ line: String) {
        print(line)
        log += line + "\n"
    }
    static func main() async {
        do { try await run(URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)) }
        catch { print("FAILED:",error); exit(1) }
    }
    static func run(_ tmp: URL) async throws {
        let image = tmp.appendingPathComponent("test.jpg")
        let shot = tmp.appendingPathComponent("test.png")
        let bad = tmp.appendingPathComponent("bad.jpg")
        try Data("corrupt".utf8).write(to:bad)
        do {
            try await Media.validate(bad,type:.jpeg)
            throw Problem("invalid file passed")
        } catch let e as Problem { try expect(e.errorDescription == "Unreadable image","bad image check: \(e)") }
        let dest = try Destination(tmp)
        let history = tmp.appendingPathComponent("history.db")
        let store = try Store(dest,database:history)
        let folder = "2024/03"
        let dir = try dest.directory(folder)
        let size = try length(image)
        let date = Date(timeIntervalSince1970: 10000)
        let first = try await store.publish(image,folder:folder,id:"one",stem:"test",date:date)
        try expect(first == size, "copy size")
        let reopened = try Store(dest,database:history)
        try expect(try await reopened.existing(folder,"one") == size, "resume")
        try expect(try await reopened.existing(folder,"two") == nil,"new revision")
        _ = try await store.publish(shot,folder:folder,id:"two",stem:"test",date:nil)
        _ = try await store.publish(image,folder:folder,id:"three",stem:"test",date:nil)
        try expect(fm.fileExists(atPath:dir.appendingPathComponent("test (2).jpg").path),"collision")
        try badData(dir.appendingPathComponent("test.jpg"))
        try expect(try await reopened.existing(folder,"one") == nil,"truncation")
        try fm.removeItem(at:dir.appendingPathComponent("test.png"))
        try expect(try await reopened.existing(folder,"two") == nil,"missing file")
        try fm.createSymbolicLink(at: dest.root.appendingPathComponent("unsafe"), withDestinationURL:tmp)
        do {
            _ = try dest.directory("unsafe")
            throw Problem("symlink accepted")
        } catch is DestinationError {}
        let removable = tmp.appendingPathComponent("removable")
        try fm.createDirectory(at:removable,withIntermediateDirectories:false)
        let disk = try Destination(removable)
        try fm.removeItem(at:removable)
        do { try disk.check(); throw Problem("removed drive accepted") } catch is DestinationError {}
        do {
            try checkSpace(tmp,needed: 1 << 60)
            throw Problem("Low space check failed")
        } catch is DestinationError {}
        let pending = dir.appendingPathComponent(".photos-export-123.partial")
        var handle: OpaquePointer?
        try expect(sqlite3_open(history.path, &handle) == SQLITE_OK,"history access")
        defer { sqlite3_close(handle) }
        let sql = "UPDATE outputs SET pending='.photos-export-123.partial' WHERE name='test (2).jpg'"
        try expect(sqlite3_exec(handle,sql,nil,nil,nil) == SQLITE_OK,"simulate interruption")
        try expect(try await store.existing(folder,"three") == size,"completed rename after crash")
        try badData(pending)
        try expect(sqlite3_exec(handle,sql,nil,nil,nil) == SQLITE_OK,"simulate partial copy")
        try expect(try await store.existing(folder,"three") == nil,"partial retry")
        try expect(!fm.fileExists(atPath:pending.path),"partial cleanup")
        try expect(fm.fileExists(atPath:dir.appendingPathComponent("test (2).jpg").path),"other files preserved")
        record("PASS history, interrupted copies, collision, corruption, missing files, symlink, low space, disconnected destination")
        try expect(try Media.image(shot,preset:.small,screenshot:true) == shot,"screenshot changed")
        try expect(try Media.image(image,preset:.original,screenshot:false) == image,"original changed")
        if CommandLine.arguments.contains("--storage") { return }
        let heic = try Media.image(image,preset:.small,screenshot:false)
        try await Media.validate(heic,type:.heic)
        try expect(heic.pathExtension == "heic","HEIC conversion")
        let src = CGImageSourceCreateWithURL(heic as CFURL,nil)!
        let frame = CGImageSourceCreateImageAtIndex(src,0,nil)!
        try expect(max(frame.width,frame.height) <= 2048,"photo dimensions")
        let jpg = try Media.image(heic,preset:.compatible,screenshot:false)
        try await Media.validate(jpg,type:.jpeg)
        try expect(jpg.pathExtension == "jpeg" || jpg.pathExtension == "jpg","JPEG")
        record("PASS HEIC, JPEG, screenshot and original preservation \(size) → \(try length(heic))")
        let movie = tmp.appendingPathComponent("source.mov")
        let input = AVURLAsset(url:movie)
        for preset in [Preset.small,.balanced,.compatible,.high] {
            let out = tmp.appendingPathComponent(preset.rawValue + (preset == .compatible ? ".mp4" : ".mov"))
            let session = try Media.session(input,preset:preset)
            try await Media.render(session,to:out,preset:preset,note:{_ in})
            try await Media.validate(out,type:.movie)
            let asset = AVURLAsset(url:out)
            let track = try await asset.loadTracks(withMediaType:.video)[0]
            let transform = try await track.load(.preferredTransform)
            let size = try await track.load(.naturalSize).applying(transform)
            let fmt = try await track.load(.formatDescriptions)[0]
            let codec = CMFormatDescriptionGetMediaSubType(fmt)
            try expect(codec == (preset == .compatible ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC),"codec")
            try expect(abs(size.height) > abs(size.width),"rotation")
            if preset == .small { try expect(abs(size.width) == 720,"720p") }
            if preset == .balanced { try expect(abs(size.width) == 1080,"1080p") }
            record("PASS \(preset.rawValue) \(size) \(try length(out)) bytes")
        }
    }

    static func badData(_ url:URL) throws { try Data([1]).write(to:url) }
}
