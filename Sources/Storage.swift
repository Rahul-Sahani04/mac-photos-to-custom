import Foundation
import SQLite3
import CryptoKit

let fm = FileManager.default

func length(_ url: URL) throws -> Int64 {
    guard let n = try fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber, n.int64Value > 0 else {
        throw Problem("Empty file: \(url.lastPathComponent)")
    }
    return n.int64Value
}

func hashString(_ s: String) -> String {
    SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
}

func safeName(_ name: String) -> String {
    let clean = name.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters)).joined(separator: "-")
        .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
    var result = ""
    for c in clean {
        if result.utf8.count + String(c).utf8.count > 150 { break }
        result.append(c)
    }
    return result.isEmpty ? "Media" : result
}

struct DestinationError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func checkSpace(_ dir: URL, needed: Int64) throws {
    if let free = try dir.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
       Int64(free) < needed + 256 * 1024 * 1024 {
        throw DestinationError("Low disk space on \(dir.lastPathComponent). Free up space and run again.")
    }
}

struct Destination: Sendable {
    let base: URL
    let root: URL
    private let identity: String?

    private static func identity(of url: URL) -> String? {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let volume = attrs[.systemNumber] as? NSNumber,
              let inode = attrs[.systemFileNumber] as? NSNumber else { return nil }
        return "\(volume)-\(inode)"
    }

    init(_ selected: URL) throws {
        base = selected.standardizedFileURL.resolvingSymlinksInPath()
        root = base.appendingPathComponent("Photos Export", isDirectory: true)
        identity = Self.identity(of: base)
        try check()
    }
    func check() throws {
        guard !base.pathComponents.contains(where: { $0.lowercased().hasSuffix(".photoslibrary") }),
              fm.isWritableFile(atPath: base.path), (try? base.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw DestinationError("Choose a connected, writable folder outside the Photos library.")
        }
        if let identity, Self.identity(of: base) != identity {
            throw DestinationError("Destination changed. Choose the folder again.")
        }
    }

    func directory(_ relative: String, create: Bool = true) throws -> URL {
        try check()
        var current = base
        for part in ["Photos Export"] + relative.split(separator: "/").map(String.init) {
            guard part != ".", part != ".." else { throw DestinationError("Unsafe destination.") }
            current.appendPathComponent(part, isDirectory: true)
            if create && !fm.fileExists(atPath: current.path) {
                try fm.createDirectory(at: current, withIntermediateDirectories: false)
            }
            let info = try current.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard info.isDirectory == true, info.isSymbolicLink != true else {
                throw DestinationError("Choose a destination without shortcuts inside the export folder.")
            }
        }
        return current
    }
}

struct Record {
    let name: String
    let size: Int64
    let stamp: String
    let pending: String
    let checksum: String?
}

// Keep the exact output that the queue accepted, even if another run later
// replaces its history entry. Older records can still be skipped on export.
struct SavedFile: Sendable {
    let folder: String
    let name: String
    let size: Int64
    let stamp: String
    let checksum: String?

    static func digest(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while true {
            try Task.checkCancellation()
            guard let chunk = try autoreleasepool(invoking: { try file.read(upToCount: 1024 * 1024) }),
                  !chunk.isEmpty else { break }
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func timestamp(_ file: URL) throws -> String {
        let values = try file.resourceValues(forKeys: [.contentModificationDateKey,.isRegularFileKey,.isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw Problem("Invalid output file.") }
        return String(values.contentModificationDate?.timeIntervalSince1970 ?? 0)
    }

    func recordedURL(_ destination: Destination) throws -> URL {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { throw Problem("Invalid backup name.") }
        let url = try destination.directory(folder, create:false).appendingPathComponent(name)
        guard try Self.timestamp(url) == stamp, try length(url) == size, fm.isReadableFile(atPath:url.path) else {
            throw Problem("Backup changed or unavailable.")
        }
        return url
    }

    func matches(_ destination: Destination, checkContents: Bool) throws -> Bool {
        guard let checksum, !checksum.isEmpty else { return false }
        let url = try recordedURL(destination)
        if checkContents { return try Self.digest(url) == checksum }
        return true
    }
}

// Only this actor writes to the history and publishes files, even when encoders run in parallel.
actor Store {
    private let db: OpaquePointer
    private let lookupSQL: String
    let destination: Destination

    static var historyURL: URL {
        URL.applicationSupportDirectory.appendingPathComponent("Photos Exporter/history.sqlite")
    }

    init(_ destination: Destination, database: URL, readOnly: Bool = false) throws {
        self.destination = destination
        if !readOnly { try fm.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true) }
        var handle: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE
        guard sqlite3_open_v2(database.path, &handle,flags,nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw Problem("Cannot open local export history.")
        }
        db = handle
        sqlite3_busy_timeout(handle, 5000)
        let hasChecksums = sqlite3_table_column_metadata(handle,nil,"outputs","checksum",nil,nil,nil,nil,nil) == SQLITE_OK
        let column = readOnly && !hasChecksums ? "NULL" : "checksum"
        lookupSQL = "SELECT name,size,stamp,pending,\(column) FROM outputs WHERE id=?"
        if readOnly { return }
        let sql = "CREATE TABLE IF NOT EXISTS outputs (id TEXT PRIMARY KEY, name TEXT, size INTEGER, stamp TEXT, pending TEXT, checksum TEXT)"
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK,
              sqlite3_table_column_metadata(handle,nil,"outputs","checksum",nil,nil,nil,nil,nil) == SQLITE_OK ||
              sqlite3_exec(handle,"ALTER TABLE outputs ADD COLUMN checksum TEXT",nil,nil,nil) == SQLITE_OK else {
            sqlite3_close(handle)
            throw Problem("Cannot initialize export history.")
        }
    }

    deinit { sqlite3_close(db) }

    private func query(_ sql: String, _ values: [String]) throws -> Record? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw Problem(String(cString: sqlite3_errmsg(db)))
        }
        for (index, value) in values.enumerated() {
            guard sqlite3_bind_text(stmt, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else {
                throw Problem("Could not bind history value.")
            }
        }
        switch sqlite3_step(stmt) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            func string(_ i: Int32) -> String { String(cString: sqlite3_column_text(stmt, i)) }
            return Record(name: string(0), size: sqlite3_column_int64(stmt, 1), stamp: string(2), pending: string(3),
                          checksum: sqlite3_column_text(stmt, 4).map { String(cString:$0) })
        default: throw Problem(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func key(_ folder: String, _ id: String) -> String {
        hashString(destination.root.path + "\u{0}" + folder + "\u{0}" + id)
    }

    // Review never repairs pending exports, creates folders or modifies history.
    func completedFiles(_ folder: String, ids: [String]) throws -> [SavedFile]? {
        guard !ids.isEmpty else { return nil }
        var files = [SavedFile]()
        for id in ids {
            guard let record = try query(lookupSQL,[key(folder,id)]), record.pending.isEmpty,
                  record.size > 0, !record.stamp.isEmpty else { return nil }
            files.append(SavedFile(folder:folder,name:record.name,size:record.size,stamp:record.stamp,checksum:record.checksum))
        }
        guard Set(files.map(\.name)).count == files.count else { return nil }
        return files
    }

    func existing(_ folder: String, _ id: String) throws -> SavedFile? {
        let k = key(folder,id)
        guard let record = try query(lookupSQL, [k]),
              (record.name as NSString).lastPathComponent == record.name else { return nil }
        let dir = try destination.directory(folder)
        let url = dir.appendingPathComponent(record.name)
        if record.pending.hasPrefix(".photos-export-"), record.pending.hasSuffix(".partial"), !record.pending.contains("/") {
            let temp = dir.appendingPathComponent(record.pending)
            if fm.fileExists(atPath: temp.path) {
                _ = try SavedFile.timestamp(temp)
                try fm.removeItem(at: temp)
                _ = try query("DELETE FROM outputs WHERE id=?", [k])
                return nil
            }
        }
        guard (try? length(url)) == record.size, (try? SavedFile.timestamp(url)) == record.stamp else { return nil }
        if !record.pending.isEmpty {
            _ = try query("UPDATE outputs SET pending='' WHERE id=?", [k])
        }
        return SavedFile(folder:folder,name:record.name,size:record.size,stamp:record.stamp,checksum:record.checksum)
    }

    func publish(_ source: URL, folder: String, id: String, stem: String, date: Date?) throws -> SavedFile {
        let dir = try destination.directory(folder)
        let size = try length(source)
        try checkSpace(dir, needed: size)
        let ext = safeName(source.pathExtension)
        let base = safeName(stem)
        var target = dir.appendingPathComponent(base).appendingPathExtension(ext)
        var counter = 1
        while fm.fileExists(atPath: target.path) {
            counter += 1
            target = dir.appendingPathComponent("\(base) (\(counter))").appendingPathExtension(ext)
        }
        let part = dir.appendingPathComponent(".photos-export-\(UUID()).partial")
        let k = key(folder,id)
        let checksum = try SavedFile.digest(source)
        let sql = "INSERT OR REPLACE INTO outputs (id,name,size,stamp,pending,checksum) VALUES (?,?,?,?,?,?)"
        _ = try query(sql, [k, target.lastPathComponent, String(size), "", part.lastPathComponent, checksum])
        defer { try? fm.removeItem(at: part) }
        try fm.copyItem(at: source, to: part)
        guard try length(part) == size else { throw Problem("Incomplete copy of \(target.lastPathComponent)") }
        if let date { try? fm.setAttributes([.creationDate:date, .modificationDate:date], ofItemAtPath: part.path) }
        try Task.checkCancellation()
        _ = try query(sql, [k, target.lastPathComponent, String(size), try SavedFile.timestamp(part), part.lastPathComponent, checksum])
        try fm.moveItem(at: part, to: target)
        guard try length(target) == size else { throw Problem("Could not verify saved file.") }
        let stamp = try SavedFile.timestamp(target)
        _ = try query(sql, [k, target.lastPathComponent, String(size), stamp, "", checksum])
        return SavedFile(folder:folder,name:target.lastPathComponent,size:size,stamp:stamp,checksum:checksum)
    }
}

// A process lock lets the next run discard incomplete staging files after a crash.
final class Scratch {
    let url: URL
    private let lock: FileHandle

    init() throws {
        let root = fm.temporaryDirectory.appendingPathComponent("local.rsahani.PhotosExporter", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions:0o700])
        let lockURL = root.appendingPathComponent("export.lock")
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Problem("Cannot open temporary export folder.") }
        lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Problem("Another export is already running.") }
        url = root.appendingPathComponent("staging", isDirectory: true)
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions:0o700])
    }
    func finish() {
        try? fm.removeItem(at: url)
        try? lock.close()
    }
}
