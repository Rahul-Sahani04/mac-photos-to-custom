import SwiftUI

struct Dashboard: View {
    @ObservedObject var m: Model
    let stats: Stats
    private var live: Snapshot { m.snapshot }
    private var ratio: Double { Double(stats.done) / Double(max(1,stats.total)) }
    private var rate: Double { Double(stats.done) / max(m.elapsed,0.1) }
    private var accent: Color { Color(nsColor:.systemTeal) }
    private var title: String {
        if !m.exporting { return stats.stopped ? "Export stopped" : stats.failed > 0 ? "Finished with issues" : "Local export complete" }
        if m.cancelling { return "Stopping export…" }
        if m.paused { return "Paused after active files" }
        return m.trialRun ? "Trial export" : "Exporting library"
    }
    private func duration(_ seconds: Double) -> String {
        let t = Int(max(0,seconds))
        return t >= 3600 ? "\(t / 3600)h \(t / 60 % 60)m" : t >= 60 ? "\(t / 60)m \(t % 60)s" : "\(t)s"
    }
    private var eta: String {
        if m.paused || m.cancelling { return "—" }
        guard stats.done >= 2, rate > 0 else { return "Estimating…" }
        return "~" + duration(ceil(Double(stats.remaining)/rate))
    }
    private var savings: String {
        if live.unknown { return "Unknown" }
        let delta = live.input - live.output
        return delta < 0 ? bytes(-delta) + " larger" : bytes(delta)
    }

    var body: some View {
        VStack(spacing:0) {
            ScrollView {
                VStack(alignment:.leading,spacing:22) {
                    HStack(alignment:.center) {
                        VStack(alignment:.leading,spacing:6) {
                            Text(title).font(.largeTitle.bold())
                            Text("\(stats.done.formatted()) of \(stats.total.formatted()) items  ·  \(m.settings.performance.rawValue) performance  ·  \(m.settings.preset.rawValue) compression")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(ratio.formatted(.percent.precision(.fractionLength(1)))).font(.system(size:36,weight:.medium,design:.rounded)).monospacedDigit()
                    }
                    GeometryReader { geo in
                        Capsule().fill(.quaternary).overlay(alignment:.leading) {
                            Capsule().fill(accent.gradient).frame(width:geo.size.width * ratio)
                        }
                    }.frame(height:9)
                    HStack(spacing:14) {
                        metric("Exported",stats.exported.formatted(),.primary)
                        metric("Skipped",stats.skipped.formatted(),.secondary)
                        metric("Failed",stats.failed.formatted(),stats.failed > 0 ? .red : .secondary)
                        metric(m.exporting ? "Retrying" : "Retries",(m.exporting ? live.retrying : live.retries).formatted(),.secondary)
                        metric("Remaining",stats.remaining.formatted(),.primary)
                    }
                    Divider()
                    HStack(alignment:.top,spacing:30) {
                        VStack(alignment:.leading,spacing:14) {
                            Label("Transfer",systemImage:"arrow.down.doc").font(.headline)
                            row("Average speed",stats.done == 0 ? "—" : String(format:"%.2f items/s",rate))
                            row(m.exporting ? "Estimated time left" : "Elapsed time",m.exporting ? eta : duration(m.elapsed))
                            row("Source size",bytes(live.input) + (live.unknown ? " + unknown" : ""))
                            row("Written · \(live.files) files",bytes(live.output))
                            row("Storage saved",savings)
                        }.frame(maxWidth:.infinity)
                        Divider()
                        VStack(alignment:.leading,spacing:14) {
                            Label("System",systemImage:"gauge.with.dots.needle.50percent").font(.headline)
                            row("Thermal state",live.thermal)
                            row("Memory pressure",live.memory)
                            row("Image concurrency","Up to \(live.slots)")
                            row("Waiting for iCloud",stats.waitingCloud.formatted())
                            row("Local destination",live.destination)
                        }.frame(maxWidth:.infinity)
                    }.monospacedDigit()
                    Divider()
                    if m.exporting {
                        VStack(alignment:.leading,spacing:10) {
                            Text("Active files").font(.headline)
                            if live.active.isEmpty { Text(m.paused ? "Waiting to resume" : "Checking export queue…").foregroundStyle(.secondary) }
                            ForEach(live.active.keys.sorted(),id:\.self) { id in
                                if let entry = live.active[id] {
                                    HStack {
                                        Text(entry.retry ? "Retrying" : entry.stage.rawValue).foregroundStyle(accent).frame(width:90,alignment:.leading)
                                        Text(entry.name).lineLimit(1).truncationMode(.middle)
                                        Spacer()
                                        Text(entry.detail).foregroundStyle(.secondary).monospacedDigit()
                                    }
                                }
                            }
                        }
                    } else if stats.remaining > 0 {
                        Text("To finish the remaining items, run the same selection again with skipping enabled.")
                    }
                    if let destination = m.destination {
                        Label(destination.appendingPathComponent("Photos Export").path(percentEncoded:false),systemImage:"folder")
                            .lineLimit(1).truncationMode(.middle).help(destination.path)
                        Text("Sizes cover files written this run. Check Google Drive separately for cloud sync.").font(.callout).foregroundStyle(.secondary)
                    }
                }.padding(26)
            }
            if !m.exporting, m.cleanup != nil || m.removedCount > 0 {
                Divider()
                HStack(spacing:12) {
                    Image(systemName:"photo.on.rectangle").font(.title2).foregroundStyle(accent)
                    VStack(alignment:.leading,spacing:3) {
                        Text(m.removedCount > 0 ? "Removed from Photos · \(m.removedCount.formatted())" : "Remove backed-up items from Photos").font(.headline)
                        Text(m.removedCount > 0 ? "Your exported files are unchanged. You can recover items in Recently Deleted." :
                                "Check your copies first. Deletions sync across devices with iCloud Photos.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if m.cleanup != nil {
                        Button("Review for removal…") { m.showCleanup = true }.controlSize(.large)
                    }
                }.padding(.horizontal,24).padding(.vertical,14)
            }
            Divider()
            HStack {
                if !stats.issues.isEmpty {
                    Button("View issues (\(stats.issues.count))") { m.showIssues = true }
                }
                Spacer()
                if m.exporting {
                    Button(m.paused ? "Resume" : "Pause") { m.pause() }.disabled(m.cancelling)
                    Button("Cancel") { m.cancel() }.disabled(m.cancelling)
                } else {
                    if !stats.failedIDs.isEmpty {
                        Button("Retry failed (\(stats.failed))") { m.retryFailed() }
                    }
                    Button("Show files") {
                        if let url = m.destination { NSWorkspace.shared.open(url.appendingPathComponent("Photos Export")) }
                    }
                    Button("Back to settings") { m.back() }.buttonStyle(.borderedProminent)
                }
            }.controlSize(.large).padding(20)
        }.sheet(isPresented:$m.showCleanup) {
            if let cleanup = m.cleanup {
                CleanupReview(cleanup:cleanup,scope:m.trialRun ? "Trial export" : "This export",onRemoved:m.didRemove)
            }
        }.sheet(isPresented:$m.showIssues) {
            VStack(alignment:.leading,spacing:16) {
                Text("Export issues").font(.title2.bold())
                List(stats.issues.indices,id:\.self) { i in Text(stats.issues[i]).textSelection(.enabled) }
                HStack {
                    Button("Save issues…") { m.report() }
                    Spacer()
                    Button("Done") { m.showIssues = false }.keyboardShortcut(.defaultAction)
                }
            }.padding(22).frame(width:650,height:400)
        }
    }

    private func metric(_ name:String,_ value:String,_ color:Color) -> some View {
        VStack(alignment:.leading,spacing:6) {
            Text(name).foregroundStyle(.secondary)
            Text(value).font(.title.bold()).foregroundStyle(color).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private func row(_ name:String,_ value:String) -> some View {
        HStack {
            Text(name).foregroundStyle(.secondary)
            Spacer()
            Text(value).fontWeight(.medium)
        }
    }
}
