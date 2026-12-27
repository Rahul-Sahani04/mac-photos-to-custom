import SwiftUI
import Photos

// Use the property wrapper so sandboxed builds do not need the SwiftUI macro plugin.
private typealias ViewState<Value> = SwiftUI.State<Value>

struct CleanupReview: View {
    let cleanup: Cleanup
    let scope: String
    let onRemoved: (Set<String>) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var loading = true
    @ViewState private var eligible = [Item]()
    @ViewState private var selected = Set<String>()
    @ViewState private var confirming = false
    @ViewState private var operation: Task<Void,Never>?
    @ViewState private var verified = 0
    @ViewState private var failure: String?

    @ViewState private var checked: Cleanup?
    @ViewState private var olderIDs = Set<String>()
    @ViewState private var checkingCount: Int?
    private var current: Cleanup { checked ?? cleanup }
    private var needsCheck: Bool { selected.contains { current.hasOlderCopy($0) } }
    private var legacyWarning: String {
        "Older backups have no export-time checksum. The app can check readability and detect changes since review, but cannot prove the files are identical to the original export."
    }
    private var warning: String {
        cleanup.preset == .original
            ? "Original files omit Photos edits, albums and edit history."
            : "The \(cleanup.preset.rawValue) preset can reduce quality or save only an edited copy. Export with Original first if you need the source files."
    }

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Text("Remove from Photos").font(.title2.bold())
            Text("\(scope) · \(cleanup.preset.rawValue) · \(cleanup.destination.root.path(percentEncoded:false))")
                .lineLimit(2).truncationMode(.middle).foregroundStyle(.secondary)
            Label {
                Text("\(warning) Check your files and any cloud uploads before deleting.").fixedSize(horizontal:false,vertical:true)
            } icon: { Image(systemName:"exclamationmark.triangle.fill").foregroundStyle(.orange) }
            if loading {
                ProgressView("Checking Photos and exported files…").frame(maxWidth:.infinity,maxHeight:.infinity)
            } else if eligible.isEmpty {
                ContentUnavailableView("No items available for removal",systemImage:"photo.stack")
            } else {
                HStack {
                    Text("\(selected.count.formatted()) of \(eligible.count.formatted()) selected").monospacedDigit()
                    Spacer()
                    Button("Select all") { selected = Set(eligible.map(\.id)) }
                    Menu("Select only") {
                        if !olderIDs.isEmpty {
                            Button("Older backups (\(olderIDs.count.formatted()))") { selected = olderIDs }
                        }
                        Button("Photos") { select(.image) }
                        Button("Videos") { select(.video) }
                    }.fixedSize()
                    Button("Clear") { selected.removeAll() }.disabled(selected.isEmpty)
                }.disabled(operation != nil)
                List(eligible,id:\.id) { item in
                    HStack {
                        Toggle(isOn:Binding(get:{ selected.contains(item.id) },set:{ enabled in
                            if enabled { selected.insert(item.id) } else { selected.remove(item.id) }
                        })) {
                            HStack(spacing:10) {
                                LibraryThumbnail(item:item)
                                VStack(alignment:.leading,spacing:3) {
                                    Text(item.name).lineLimit(1).truncationMode(.middle)
                                    Label(item.kind.rawValue,systemImage:item.kind.icon).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }.toggleStyle(.checkbox)
                        if item.asset.isFavorite { Image(systemName:"heart.fill").foregroundStyle(.pink).help("Favorite") }
                        Spacer()
                        if let date = item.asset.creationDate {
                            Text(date.formatted(date:.abbreviated,time:.shortened)).foregroundStyle(.secondary)
                        }
                        Button {
                            let files = (cleanup.outputs[item.id] ?? []).map {
                                cleanup.destination.root.appendingPathComponent($0.folder).appendingPathComponent($0.name)
                            }
                            NSWorkspace.shared.activateFileViewerSelecting(files)
                        } label: { Image(systemName:"folder") }
                        .buttonStyle(.borderless).help("Show exported files in Finder").accessibilityLabel("Show exported files in Finder")
                    }.padding(.vertical,3)
                }.listStyle(.bordered).disabled(operation != nil)
            }
            if !olderIDs.isEmpty {
                Text("\(olderIDs.count.formatted()) older backups. \(legacyWarning) Checking may download files from Drive.")
                    .font(.callout).fixedSize(horizontal:false,vertical:true)
            }
            if !loading && eligible.count < cleanup.items.count {
                Text("\((cleanup.items.count - eligible.count).formatted()) excluded. Hidden items, bursts, restricted items and changed or unreadable backups stay in Photos.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            if let failure { Text(failure).foregroundStyle(.red).fixedSize(horizontal:false,vertical:true) }
            HStack {
                if let operation {
                    let total = checkingCount ?? selected.count
                    let waiting = checkingCount == nil && verified == total
                    ProgressView(value:Double(verified),total:Double(max(1,total))).frame(width:130)
                    Text(waiting ? "Waiting for Photos…" : "Checking backups · \(verified.formatted()) of \(total.formatted())")
                    Spacer()
                    Button("Cancel") { operation.cancel() }.disabled(waiting)
                } else {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    if needsCheck {
                        Button("Check older backups") { checkOlder() }.buttonStyle(.borderedProminent)
                    } else {
                        Button("Remove from Photos…",role:.destructive) { confirming = true }
                            .disabled(selected.isEmpty)
                    }
                }
            }.controlSize(.large)
        }
        .padding(24).frame(width:720,height:560)
        .interactiveDismissDisabled(operation != nil)
        .task {
            defer { loading = false }
            do {
                eligible = try await cleanup.review()
                olderIDs = Set(eligible.map(\.id).filter { cleanup.hasOlderCopy($0) })
            }
            catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
        .alert("Delete \(selected.count.formatted()) \(selected.count == 1 ? "item" : "items") from your Photos library?",isPresented:$confirming) {
            Button("Cancel",role:.cancel) {}
            Button("Delete from Photos",role:.destructive) { remove() }
        } message: {
            Text("With iCloud Photos, deletion also affects your other devices and anyone sharing these items in an iCloud Shared Library. Photos moves items to Recently Deleted. Exported files stay in Finder.\n\n\(warning)" + (selected.isDisjoint(with:olderIDs) ? "" : "\n\n" + legacyWarning))
        }
    }

    private func select(_ type: PHAssetMediaType) {
        selected = Set(eligible.lazy.filter { $0.asset.mediaType == type }.map(\.id))
    }

    private func checkOlder() {
        let review = current
        let ids = selected.filter { review.hasOlderCopy($0) }
        checkingCount = ids.count
        failure = nil
        verified = 0
        operation = Task {
            defer { operation = nil; checkingCount = nil }
            do {
                let result = try await review.checkOlderCopies(Array(ids)) { count in
                    await MainActor.run { verified = count }
                }
                checked = result
                let failed = ids.filter { result.outputs[$0] == nil }
                if !failed.isEmpty {
                    let example = eligible.first { failed.contains($0.id) }?.name ?? "unknown file"
                    failure = "Excluded \(failed.count.formatted()) items that failed checks, including \(example). Check the folder and Drive availability."
                    selected.subtract(failed)
                    olderIDs.subtract(failed)
                    eligible.removeAll { failed.contains($0.id) }
                }
            } catch {
                failure = Task.isCancelled ? "Check cancelled." : error.localizedDescription
            }
        }
    }

    private func remove() {
        let ids = selected
        failure = nil
        verified = 0
        operation = Task {
            defer { operation = nil }
            do {
                try await current.remove(ids) { count in
                    await MainActor.run { verified = count }
                }
                dismiss()
                onRemoved(ids)
            } catch {
                let e = error as NSError
                if Task.isCancelled || (e.domain == PHPhotosErrorDomain && e.code == PHPhotosError.Code.userCancelled.rawValue) {
                    failure = "Removal cancelled."
                } else {
                    failure = "Removal failed. \(error.localizedDescription)"
                }
            }
        }
    }
}

private struct LibraryThumbnail: View {
    let item: Item
    @ViewState private var image: NSImage?
    @ViewState private var request: PHImageRequestID?

    var body: some View {
        Group {
            if let image {
                Image(nsImage:image).resizable().scaledToFill()
            } else {
                Image(systemName:item.kind.icon).foregroundStyle(.secondary)
            }
        }
        .frame(width:44,height:44).background(.quaternary).clipShape(RoundedRectangle(cornerRadius:5))
        .accessibilityHidden(true)
        .onAppear {
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = false
            options.deliveryMode = .fastFormat
            request = PHImageManager.default().requestImage(for:item.asset,targetSize:CGSize(width:96,height:96),
                                                            contentMode:.aspectFill,options:options) { result,_ in
                Task { @MainActor in
                    if request != nil { image = result }
                }
            }
        }
        .onDisappear {
            if let request { PHImageManager.default().cancelImageRequest(request) }
            request = nil
            image = nil
        }
    }
}
