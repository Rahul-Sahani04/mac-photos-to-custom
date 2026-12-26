import SwiftUI

@main struct ExporterApp: App {
    @StateObject private var model = Model()
    var body: some Scene {
        Window("Photos Exporter", id: "main") {
            ExportView(m: model)
                .frame(minWidth: 830, minHeight: 620)
                .onAppear { NSApp.setActivationPolicy(.regular); NSApp.activate(ignoringOtherApps: true) }
        }
        .defaultSize(width: 920, height: 680)
        .windowResizability(.contentMinSize)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}

struct ExportView: View {
    @ObservedObject var m: Model
    private let teal = Color(red: 0.02,green: 0.48,blue: 0.49)

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sidebar.frame(width: 290).background(.quaternary.opacity(0.45))
                Divider()
                ScrollView { details.padding(26) }
            }
            .disabled(m.busy)
            Divider()
            footer.padding(.horizontal,24).padding(.vertical,18)
        }
        .tint(teal)
        .alert("Photos Exporter", isPresented: Binding(get: {m.error != nil}, set: { if !$0 { m.error = nil } })) {
            Button("OK") { m.error = nil }
        } message: { Text(m.error ?? "") }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "photo.stack.fill").font(.title).foregroundStyle(teal)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Photos Library").font(.title3.bold())
                    Text(m.limited ? "Limited access" : "System Photo Library").foregroundStyle(.secondary)
                }
            }
            Button { m.scan() } label: {
                Label(m.scanned ? "Scan again" : "Scan library", systemImage: m.scanned ? "arrow.clockwise" : "magnifyingglass").frame(maxWidth: .infinity)
            }.controlSize(.large).buttonStyle(.bordered).keyboardShortcut("r", modifiers: .command)
            Divider()
            HStack {
                Text("Media types").font(.headline)
                Spacer()
                Button(m.settings.kinds.count == Kind.allCases.count ? "Clear" : "Select all") {
                    m.settings.kinds = m.settings.kinds.count == Kind.allCases.count ? [] : Set(Kind.allCases)
                }.buttonStyle(.link)
            }
            ForEach(Kind.allCases,id: \.self) { kind in
                HStack {
                    Toggle(isOn: Binding(get: { m.settings.kinds.contains(kind) }, set: { on in
                        if on { m.settings.kinds.insert(kind) } else { m.settings.kinds.remove(kind) }
                    })) {
                        Label(kind.rawValue, systemImage: kind.icon)
                    }
                    Spacer()
                    Text(m.scanned ? (m.counts[kind] ?? 0).formatted() : "—").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Divider()
            Toggle("Include hidden items", isOn: $m.settings.hidden)
            Toggle("Include Shared Albums", isOn: $m.settings.shared)
                .onChange(of: m.settings.shared) { _,enabled in
                    if !enabled, m.albums.contains(where: { $0.shared && $0.id == m.settings.album }) { m.settings.album = "" }
                }
            Spacer(minLength: 0)
            Label("Originals stay in Photos", systemImage: "lock").foregroundStyle(.secondary).font(.callout)
        }.padding(22)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 19) {
            Text("Export settings").font(.title.bold())
            VStack(alignment: .leading,spacing: 12) {
                Picker("Album",selection: $m.settings.album) {
                    Text("All albums").tag("")
                    ForEach(m.albums.filter { m.settings.shared || !$0.shared }) { album in
                        Text(album.title).tag(album.id)
                    }
                }.disabled(!m.scanned)
                Toggle("Limit to date range", isOn: $m.settings.dated)
                if m.settings.dated {
                    HStack {
                        DatePicker("From", selection: $m.settings.start, in: ...m.settings.end, displayedComponents: .date)
                        DatePicker("To", selection: $m.settings.end, in: m.settings.start..., displayedComponents: .date)
                    }
                }
            }
            Divider()
            VStack(alignment: .leading,spacing: 10) {
                Text("Destination").font(.headline)
                HStack(spacing: 12) {
                    Image(systemName: "folder.fill").font(.title).foregroundStyle(teal)
                    Text(m.destination?.appendingPathComponent("Photos Export").path(percentEncoded: false) ?? "Choose a folder in Finder")
                        .lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                    Spacer()
                    Button("Browse…") { m.choose() }
                }.padding(13).background(.quaternary,in: RoundedRectangle(cornerRadius: 12))
                Text("For Google Drive, select My Drive under the correct account. Drive handles cloud sync after files are saved.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Picker("Compression", selection: $m.settings.preset) {
                    ForEach(Preset.allCases,id: \.self) { Text($0.rawValue).tag($0) }
                }
                Text(m.settings.preset.detail).font(.callout).foregroundStyle(.secondary)
                Picker("Organize by",selection: $m.settings.layout) {
                    ForEach(Layout.allCases,id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
            Divider()
            Toggle("Skip previously exported files", isOn: $m.settings.skip)
            Toggle("Download missing files from iCloud", isOn: $m.settings.network)
            Text("Supported metadata, including location, is retained where possible. Live Photos and RAW originals are preserved.")
                .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal:false,vertical:true)
        }
    }

    @ViewBuilder private var footer: some View {
        if m.busy {
            VStack(alignment: .leading,spacing: 10) {
                HStack {
                    VStack(alignment: .leading,spacing: 5) {
                        Text(m.cancelling ? "Stopping after active requests…" : m.paused ? "Paused after active files" : m.activity).lineLimit(1).truncationMode(.middle)
                        if let stats = m.stats {
                            TimelineView(.periodic(from: m.started,by: 1)) { context in
                                Text(summary(stats, context.date)).monospacedDigit().font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Spacer()
                    if m.exporting { Button(m.paused ? "Resume" : "Pause") { m.pause() }.disabled(m.cancelling) }
                    Button("Cancel") { m.cancel() }.disabled(m.cancelling)
                }
                if let stats = m.stats { ProgressView(value: Double(stats.done), total: Double(max(stats.total,1))) }
                else { ProgressView().progressViewStyle(.linear) }
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                if let s = m.stats {
                    HStack {
                        Text("\(s.stopped ? "Stopped" : "Local export finished") · \(s.exported) saved · \(s.skipped) skipped · \(s.failed) failed · \(bytes(s.output)) written · \(bytes(max(0,s.input-s.output))) saved").font(.callout)
                        Spacer()
                        if !s.issues.isEmpty { Button("Save issues…") { m.report() } }
                        Button("Show files") {
                            if let url = m.destination { NSWorkspace.shared.open(url.appendingPathComponent("Photos Export")) }
                        }
                        Button { m.stats = nil } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                    }
                }
                HStack {
                    VStack(alignment: .leading,spacing: 4) {
                        Text(m.scanned ? "\(m.selected.formatted()) items selected" : "Scan your library to get started").font(.headline)
                        Text(m.scanned ? m.sizes : "Photos access is requested when you scan.").help("Size estimates use rough preset ratios before skipping existing items. Run a trial for actual sizes.").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Group {
                        Button("Trial export (\(min(m.selected,20)))") { m.start(trial:true) }
                            .help("Save a sample in your selected folder. The full run can skip these files.")
                        Button("Start export") { m.start(trial:false) }.buttonStyle(.borderedProminent)
                    }.controlSize(.large).disabled(m.destination == nil || m.selected == 0)
                }
            }
        }
    }

    private func summary(_ stats: Stats, _ now: Date) -> String {
        let elapsed = max(1, now.timeIntervalSince(m.started))
        let rate = Double(stats.done)/elapsed
        let eta = rate > 0 && !m.paused ? " · ~\(Int(ceil(Double(stats.total - stats.done)/rate/60))) min left" : ""
        let saved = stats.input - stats.output
        return "\(stats.done)/\(stats.total) · \(stats.failed) failed · \(bytes(max(0,saved))) saved" +
            (m.paused ? "" : String(format: " · %.1f items/min",rate*60) + eta)
    }
}
