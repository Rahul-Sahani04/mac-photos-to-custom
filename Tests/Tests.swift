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
    @StateObject var preview = Model()
    var body: some Scene {
        Window("Exporter Checks", id: "checks") {
            if let stats = preview.stats {
                Dashboard(m:preview,stats:stats).frame(width:900,height:660)
            } else {
            VStack {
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
            Button("Preview dashboard") {
                preview.elapsed = 19
                preview.exporting = true
                preview.snapshot = Snapshot(active:[
                    "1":Activity(name:"sample.mov",stage:.encoding,detail:"Encoding · 42%"),
                    "2":Activity(name:"fixture.heic",stage:.cloud,detail:"Downloading · 18%")],
                    thermal:"Normal",memory:"Normal",destination:"Writable",slots:3,input:345000000,output:205000000,files:18)
                preview.stats = Stats(total:20,exported:14,skipped:1,failed:1,issues:["example.jpg · Simulated error"])
            }.padding()
            }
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
        try expect(first.size == size, "copy size")
        let reopened = try Store(dest,database:history)
        try expect(try await reopened.existing(folder,"one")?.size == size, "resume")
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
        try expect(try await store.existing(folder,"three")?.size == size,"completed rename after crash")
        try badData(pending)
        try expect(sqlite3_exec(handle,sql,nil,nil,nil) == SQLITE_OK,"simulate partial copy")
        try expect(try await store.existing(folder,"three") == nil,"partial retry")
        try expect(!fm.fileExists(atPath:pending.path),"partial cleanup")
        try expect(fm.fileExists(atPath:dir.appendingPathComponent("test (2).jpg").path),"other files preserved")
        record("PASS history, interrupted copies, collision, corruption, missing files, symlink, low space, disconnected destination")
        try expect(try Media.image(shot,preset:.small,screenshot:true) == shot,"screenshot changed")
        try expect(try Media.image(image,preset:.original,screenshot:false) == image,"original changed")
        try await testQueue(tmp)
        try await checkCleanup(tmp)
        try await checkPerformance(tmp)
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

private struct Fixture: ExportItem {
    let index: Int
    var id: String { "fixture-\(index)" }
    var name: String { id }
    var kind: Kind { Kind.allCases[index % Kind.allCases.count] }
    var heavy: Bool { [.video,.live,.recording].contains(kind) }
}

private actor Probe {
    var running = 0
    var heavy = 0
    var peakHeavy = 0
    var peakLight = 0
    var started = 0

    func enter(_ item: Fixture) {
        started += 1
        running += 1
        if item.heavy { heavy += 1 }
        peakHeavy = max(peakHeavy,heavy)
        peakLight = max(peakLight,running - heavy)
    }

    func leave(_ item: Fixture) {
        running -= 1
        if item.heavy { heavy -= 1 }
    }

    func check() throws {
        try expect(running == 0 && peakHeavy <= 1 && peakLight <= 3,"worker limit or lifetime")
    }
}

extension Tests {
    static func testQueue(_ tmp: URL) async throws {
        let items = (0..<100).map(Fixture.init)
        let trial = sample(items)
        try expect(Set(trial.map(\.id)).count == 20 && Set(trial.map(\.kind)).count == 6,"trial selection")
        let db = tmp.appendingPathComponent("trial.sqlite")
        for round in 0..<2 {
            let store = try Store(Destination(tmp),database:db)
            let queue = ExportQueue(trial,limit:{ 3 },update:{ _ in })
            let probe = Probe()
            let stats = await queue.run { job in
                await probe.enter(job)
                let file = tmp.appendingPathComponent(job.heavy ? "source.mov" : "test.jpg")
                var result = Receipt()
                if try await store.existing("trial",job.id) == nil {
                    result.output = try await store.publish(file,folder:"trial",id:job.id,stem:job.name,date:nil).size
                    result.written = 1
                }
                await probe.leave(job)
                return result
            }
            try await probe.check()
            try expect(stats.done == 20 && stats.exported == (round == 0 ? 20 : 0) && stats.skipped == (round == 0 ? 0 : 20),"trial copy and resume")
        }
        for _ in 0..<100 {
            let queue = ExportQueue(trial,limit:{ 3 },update:{ _ in })
            let stats = await queue.run { _ in
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Receipt, Error>) in
                    let callback = FinalCallback(continuation)
                    DispatchQueue.global().async {
                        callback.finish { Receipt(written: 1) }
                        callback.finish { fatalError("Consumed duplicate callback") }
                    }
                }
            }
            try expect(stats.exported == 20 && !stats.stopped,"repeated trial completion")
        }
        let probe = Probe()
        let task = Task {
            await ExportQueue(items,limit:{ 3 },update:{ _ in }).run { job in
                await probe.enter(job)
                try? await Task.sleep(for:.seconds(5))
                await probe.leave(job)
                try Task.checkCancellation()
                return Receipt()
            }
        }
        while await probe.started < 4 { try await Task.sleep(for:.milliseconds(1)) }
        task.cancel()
        try expect(await task.value.stopped,"cancel during trial")
        try await probe.check()
        let stopped = await ExportQueue(items,limit:{ 3 },update:{ _ in }).run { job in
            if job.heavy { throw DestinationError("Disconnected") }
            try await Task.sleep(for:.seconds(1))
            return Receipt()
        }
        try expect(stopped.stopped && stopped.failed == 1 && stopped.message == "Disconnected","stop on destination error")
        let mixed = await ExportQueue(trial,limit:{ 2 },update:{ _ in }).run { job in
            if job.kind == .photo { throw Problem("Unreadable") }
            return Receipt(written: 1)
        }
        try expect(mixed.done == 20 && mixed.failed == trial.filter { $0.kind == .photo }.count,"isolated per-item failure")
        record("PASS 20-item trial, resume, 100 queue runs, duplicate callbacks, cancellation, destination and file errors")
    }
}

extension Tests {
    static func checkPerformance(_ tmp: URL) async throws {
        let folder = tmp.appendingPathComponent("cache/scan.plist")
        var cache = ScanCache(folder)
        let date = Date(timeIntervalSince1970:12345)
        cache.entries["a"] = ScanEntry(revision:date,kind:.video,name:"video.mov",size:123)
        cache.save()
        let reload = ScanCache(folder)
        try expect(reload.lookup("a",revision:date)?.size == 123,"cache reuse")
        try expect(reload.lookup("a",revision:date.addingTimeInterval(1)) == nil && reload.lookup("b",revision:date) == nil,"cache invalidation")
        try badData(folder)
        try expect(ScanCache(folder).entries.isEmpty,"cache corruption fallback")
        func capacity(_ mode:Performance,_ pressure:Bool = false,_ thermal:ProcessInfo.ThermalState = .nominal) -> Int {
            mode.ceiling(memoryGB:16,pressure:pressure,thermal:thermal,lowPower:false)
        }
        try expect(capacity(.maximum) == 4 && capacity(.balanced) == 3 && capacity(.low) == 1,"mode limits")
        try expect(capacity(.maximum,true) == 1 && capacity(.maximum,false,.serious) == 1,"system pressure")
        var control = Throughput()
        for time in [0,1,2,3,4,6,8,10,12] { control.completed(at:Double(time),ceiling:4) }
        try expect(control.slots(ceiling:4) == 3,"throughput decline")
        for time in 13...16 { control.completed(at:Double(time),ceiling:4) }
        try expect(control.slots(ceiling:4) == 4,"throughput recovery")

        let jobList = (0..<60).map(Fixture.init)
        let monitor = Monitor(.low)
        let processors = Processors()
        let probe = Probe()
        let queue = ExportQueue(jobList,limit:{ 4 },update:{ _ in })
        let final = await queue.run(downloads:2,cloud:{ job, needed in
            try expect(needed.index == 1,"component handoff")
            return try await processors.withSlot(heavy:job.heavy,monitor:monitor) {
                await probe.enter(job)
                try await Task.sleep(for:.milliseconds(3))
                await probe.leave(job)
                return Receipt(output:10,written:1)
            }
        }) { job in
            if job.index % 2 == 0 { throw CloudNeeded(index:1) }
            return Receipt(output:1,written:1)
        }
        try expect(final.exported == 60 && final.output == 330 && final.waitingCloud == 0,"local and cloud completion")
        let peak = await probe.peakLight
        try expect(peak == 1,"low power encoder limit")
        try await probe.check()
        let offline = await ExportQueue(jobList,limit:{ 2 },update:{ _ in }).run { _ in throw CloudNeeded() }
        try expect(offline.failedIDs.count == 60 && offline.remaining == 0,"failed item accounting")
        monitor.saved(15,original:35)
        monitor.saved(10,original:nil)
        let snap = monitor.snapshot(destination:"Writable")
        try expect(snap.output == 25 && snap.files == 2 && snap.unknown && snap.slots == 1,"dashboard totals")
        record("PASS scan cache, adaptive limits, iCloud handoff, failed IDs, stage bounds and dashboard counters")
    }
}

extension Tests {
    static func checkCleanup(_ tmp: URL) async throws {
        let destination = try Destination(tmp)
        let folder = "cleanup"
        let dir = try destination.directory(folder)
        let db = tmp.appendingPathComponent("legacy.sqlite")
        var handle: OpaquePointer?
        try expect(sqlite3_open(db.path,&handle) == SQLITE_OK,"open legacy database")
        let sql = "CREATE TABLE outputs (id TEXT PRIMARY KEY, name TEXT, size INTEGER, stamp TEXT, pending TEXT)"
        try expect(sqlite3_exec(handle,sql,nil,nil,nil) == SQLITE_OK,"create legacy history")
        sqlite3_close(handle)
        let oldDB = try Store(destination,database:db,readOnly:true)
        try expect(try await oldDB.completedFiles(folder,ids:["missing"]) == nil,"read-only pre-checksum schema")

        let store = try Store(destination,database:db)
        let date = Date(timeIntervalSince1970:10000)
        let image = tmp.appendingPathComponent("test.jpg")
        let still = try await store.publish(image,folder:folder,id:"still",stem:"pair",date:date)
        let motion = try await store.publish(tmp.appendingPathComponent("source.mov"),folder:folder,id:"motion",stem:"pair",date:date)
        let legacy = try await store.publish(image,folder:folder,id:"legacy",stem:"legacy",date:date)
        _ = try await store.publish(image,folder:folder,id:"pending",stem:"pending",date:date)
        try expect(sqlite3_open(db.path,&handle) == SQLITE_OK,"reopen history")
        try expect(sqlite3_exec(handle,"UPDATE outputs SET checksum=NULL WHERE name='legacy.jpg'",nil,nil,nil) == SQLITE_OK,"simulate legacy entry")
        try expect(sqlite3_exec(handle,"UPDATE outputs SET pending='temp' WHERE name='pending.jpg'",nil,nil,nil) == SQLITE_OK,"simulate unfinished entry")
        sqlite3_close(handle)
        let reopened = try Store(destination,database:db)
        guard let reused = try await reopened.existing(folder,"still"),
              let old = try await reopened.existing(folder,"legacy") else { throw Problem("skip history lost") }
        try expect(reused.checksum == still.checksum && reused.checksum != nil,"checksum persistence")
        try expect(old.name == legacy.name && old.checksum == nil,"legacy skip")
        let history = try Store(destination,database:db,readOnly:true)
        try expect(try await history.completedFiles(folder,ids:["legacy","motion"])?.count == 2,"rebuild selection from history")
        try expect(try await history.completedFiles(folder,ids:["legacy","missing"]) == nil,"incomplete pair in history")
        try expect(try await history.completedFiles(folder,ids:["pending"]) == nil,"pending export included in history")
        try expect(try await history.completedFiles("other",ids:["legacy"]) == nil,"wrong layout")

        let jobs = (0..<4).map(Fixture.init)
        let queue = ExportQueue(jobs,limit:{ 2 },update:{ _ in })
        let stats = await queue.run(downloads:1,cloud:{ job,partial in
            if job.index == 1 { throw Problem("failed second component") }
            var receipt = partial.receipt
            receipt.files.append(motion)
            receipt.written += 1
            return receipt
        }) { job in
            if job.index < 2 { throw CloudNeeded(index:1,receipt:Receipt(files:[reused])) }
            return Receipt(files:[job.index == 2 ? old : reused])
        }
        let outputs = await queue.completed
        try expect(stats.exported == 1 && stats.skipped == 2 && stats.failed == 1,"mixed backup accounting")
        try expect(outputs[jobs[0].id]?.count == 2 && outputs[jobs[1].id] == nil,"partial item offered for removal")
        let cleanup = Cleanup(destination:destination,preset:.original,items:[],outputs:outputs)
        let pair = jobs[0].id
        let single = jobs[3].id
        try await cleanup.verify([pair,single]) { _ in }
        func reject(_ ids:[String],_ reason:String) async throws {
            do { try await cleanup.verify(ids) { _ in } }
            catch is Problem { return }
            throw Problem(reason)
        }
        try await reject([],"empty selection")
        try await reject([pair,pair],"duplicate selection")
        try await reject([single,jobs[1].id],"failed item")
        try await reject([jobs[2].id],"unchecked legacy export")
        let legacyID = jobs[2].id
        let checked = try await cleanup.checkOlderCopies([legacyID]) { _ in }
        try expect(!checked.hasOlderCopy(legacyID) && cleanup.hasOlderCopy(legacyID),"review-only checksum")
        try await checked.verify([legacyID,single]) { _ in }
        try expect(try await history.completedFiles(folder,ids:["legacy"])?.first?.checksum == nil,"retroactive checksum written to history")
        let legacyURL = dir.appendingPathComponent(old.name)
        try Data(repeating:0,count:Int(old.size)).write(to:legacyURL)
        try fm.setAttributes([.modificationDate:date],ofItemAtPath:legacyURL.path)
        var refused = false
        do { try await checked.verify([legacyID]) { _ in } } catch is Problem { refused = true }
        try expect(refused,"legacy copy altered after review")
        let oldVideo = SavedFile(folder:folder,name:motion.name,size:motion.size,stamp:motion.stamp,checksum:nil)
        let mixed = Cleanup(destination:destination,preset:.balanced,items:[],outputs:["video":[oldVideo],"pair":[oldVideo,old]])
        let checkedMixed = try await mixed.checkOlderCopies(["video","pair"]) { _ in }
        try expect(checkedMixed.outputs["pair"] == nil,"unreadable legacy still accepted")
        try await checkedMixed.verify(["video"]) { _ in }
        record("PASS read-only history lookup, older images and videos, partial pairs, corruption and changes after review")
        try expect(Cleanup.unchanged(date,date) && !Cleanup.unchanged(date,Date()) && !Cleanup.unchanged(nil,nil),"revision check")
        let movie = dir.appendingPathComponent(motion.name)
        let writer = try FileHandle(forWritingTo:movie)
        try writer.write(contentsOf:Data([255,255,255,255]))
        try writer.close()
        try fm.setAttributes([.modificationDate:date],ofItemAtPath:movie.path)
        try expect(try motion.matches(destination,checkContents:false),"same size and timestamp fixture")
        try await reject([single,pair],"corrupt motion file")
        try fm.removeItem(at:movie)
        try await reject([pair],"missing motion file")
        try await cleanup.verify([single]) { _ in }
        let saved = dir.appendingPathComponent(still.name)
        try fm.removeItem(at:saved)
        try fm.createSymbolicLink(at:saved,withDestinationURL:image)
        try await reject([single],"symlink replacement")
        record("PASS cleanup history migration, complete and partial exports, skipped files, revisions, tampering, missing and linked files")
    }
}
