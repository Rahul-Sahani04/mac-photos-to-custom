import Foundation

enum Performance: String, CaseIterable, Sendable {
    case maximum = "Maximum Speed", balanced = "Balanced", low = "Low Power"

    func ceiling(memoryGB: UInt64, pressure: Bool, thermal: ProcessInfo.ThermalState, lowPower: Bool) -> Int {
        if pressure || thermal == .serious || thermal == .critical || lowPower || self == .low { return 1 }
        let normal = memoryGB <= 8 ? 2 : 3
        let limit = self == .maximum ? normal + 1 : normal
        return thermal == .fair ? max(1,limit - 1) : limit
    }
    var downloads: Int { self == .maximum ? 2 : 1 }
    var detail: String {
        switch self {
        case .maximum: return "More parallel work and two iCloud requests when needed."
        case .balanced: return "Adjusts image processing to throughput, heat and memory pressure."
        case .low: return "One image at a time with lower scheduling priority."
        }
    }
}

// Compare windows of completed images. Try one extra slot when there is
// headroom, back off on a material drop, and ignore skips and video duration.
struct Throughput {
    private var lastRate: Double?
    private var count = 0
    private var start: TimeInterval?
    private var target: Int?

    mutating func slots(ceiling: Int) -> Int {
        if let target, target > ceiling {
            self.target = ceiling
            start = nil
            lastRate = nil
        }
        return min(target ?? ceiling,ceiling)
    }

    mutating func completed(at time: TimeInterval, ceiling: Int) {
        let current = slots(ceiling: ceiling)
        guard let start, time - start < 60 else {
            self.start = time
            count = 0
            lastRate = nil
            return
        }
        count += 1
        let elapsed = time - start
        guard elapsed >= 4, count >= 4 else { return }
        let rate = Double(count) / elapsed
        if let lastRate, rate < lastRate * 0.8 {
            target = max(1,current - 1)
        } else {
            target = min(ceiling,current + 1)
        }
        lastRate = rate
        self.start = time
        count = 0
    }
}

enum Stage: String, Sendable {
    case reading = "Reading", cloud = "iCloud", waiting = "Queued", encoding = "Processing", saving = "Writing"
}

struct Activity: Sendable {
    let name: String
    var stage: Stage
    var detail = ""
    var retry = false
}

struct Snapshot: Sendable {
    var active: [String:Activity] = [:]
    var retries = 0
    var retrying: Int { active.values.filter(\.retry).count }
    var thermal = "Checking"
    var memory = "Checking"
    var destination = "Checking"
    var slots = 1
    var input: Int64 = 0
    var output: Int64 = 0
    var unknown = false
    var files = 0
}

// Synchronous PhotoKit callbacks can arrive much faster than the display.
final class Monitor: @unchecked Sendable {
    private let lock = NSLock()
    private var state = Snapshot()
    private var control = Throughput()
    private var pressure = false
    private let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal,.warning,.critical],queue: .global())
    let mode: Performance

    init(_ mode: Performance) {
        self.mode = mode
        state.memory = "Normal"
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let event = self.source.data
            self.lock.withLock {
                self.pressure = !event.contains(.normal)
                self.state.memory = event.contains(.critical) ? "Critical" : self.pressure ? "Elevated" : "Normal"
            }
        }
        source.resume()
    }
    deinit { source.cancel() }

    private func ceiling() -> Int {
        let p = ProcessInfo.processInfo
        let thermal = p.thermalState
        switch thermal {
        case .nominal: state.thermal = "Normal"
        case .fair: state.thermal = "Warm"
        case .serious: state.thermal = "Serious"
        case .critical: state.thermal = "Critical"
        @unknown default: state.thermal = "Unknown"
        }
        return mode.ceiling(memoryGB: p.physicalMemory >> 30,pressure: pressure,thermal: thermal,lowPower: p.isLowPowerModeEnabled)
    }
    var limit: Int { lock.withLock { control.slots(ceiling: ceiling()) } }
    func completedImage() {
        lock.withLock { control.completed(at: ProcessInfo.processInfo.systemUptime,ceiling: ceiling()) }
    }
    func stage(_ item: Item, _ stage: Stage, _ detail: String = "") {
        lock.withLock {
            let retry = state.active[item.id]?.retry ?? false
            state.active[item.id] = Activity(name:item.name,stage:stage,detail:detail,retry:retry)
        }
    }
    func progress(_ id: String, _ detail: String) {
        lock.withLock { state.active[id]?.detail = detail }
    }
    func retry(_ id: String, _ value: Bool) {
        lock.withLock {
            state.active[id]?.retry = value
            if value { state.retries += 1 }
        }
    }
    func done(_ id: String) { lock.withLock { state.active[id] = nil } }
    func saved(_ size: Int64, original: Int?) {
        lock.withLock {
            state.output += size
            state.files += 1
            if let original { state.input += Int64(original) } else { state.unknown = true }
        }
    }
    func snapshot(destination: String) -> Snapshot {
        lock.withLock {
            state.destination = destination
            state.slots = control.slots(ceiling: ceiling())
            return state
        }
    }
}

// Downloads may overlap processing. Wait for a processor before decoding
// large media and let the Store actor serialize final writes.
actor Processors {
    private var images = 0
    private var video = false

    func withSlot<T: Sendable>(heavy: Bool, monitor: Monitor, operation: () async throws -> T) async throws -> T {
        while heavy ? video : images >= monitor.limit {
            try await Task.sleep(for:.milliseconds(40))
        }
        try Task.checkCancellation()
        if heavy { video = true } else { images += 1 }
        defer { if heavy { video = false } else { images -= 1 } }
        return try await operation()
    }
}
