import SwiftUI
import ViewerooCore

struct OfflinePlaylistTransfer {
    enum Operation { case save, remove }

    let id = UUID()
    let playlistID: Int64
    let operation: Operation
    var completed = 0
    var total = 0
    var statusLabel: String { operation == .save ? "Copying for Offline…" : "Removing Offline Copies…" }
}

extension LibraryModel {
    func updateOfflineCopies(for playlist: CatalogPlaylist, operation: OfflinePlaylistTransfer.Operation) {
        guard offlineTransfer == nil, phase == .ready, libraryID == playlist.libraryID, let catalog else { return }
        let transfer = OfflinePlaylistTransfer(playlistID: playlist.id, operation: operation)
        offlineTransfer = transfer
        let stamp = work
        work[.offlineCopies] = Task {
            let worker = Task.detached(priority: .utility) {
                try Task.checkCancellation()
                if operation == .remove {
                    try catalog.removeOfflineCopies(playlistID: playlist.id)
                    return
                }
                try catalog.saveOfflineCopies(playlistID: playlist.id) { done, total in
                    Task { @MainActor in
                        guard self.offlineTransfer?.id == transfer.id else { return }
                        self.offlineTransfer?.completed = done
                        self.offlineTransfer?.total = total
                    }
                }
            }
            do {
                try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                if work === stamp { notify(operation == .save ? "Offline copies saved" : "Offline copies removed") }
            } catch {
                if work === stamp {
                    if Task.isCancelled { notify("Copying stopped") }
                    else { notify(error.localizedDescription, kind: .error) }
                }
            }
            guard work === stamp else { return }
            await reload()?.value
            guard work === stamp, offlineTransfer?.id == transfer.id else { return }
            offlineTransfer = nil
            stamp[.offlineCopies] = nil
        }
    }
}

struct OfflinePlaylistControl: View {
    let model: LibraryModel
    let playlist: CatalogPlaylist
    @State private var showOptions = false
    @State private var confirmRemoval = false

    var body: some View {
        let transfer = model.offlineTransfer
        let active = transfer?.playlistID == playlist.id ? transfer : nil
        Button(active?.statusLabel ?? "Offline Copies…", systemImage: "internaldrive") {
            showOptions.toggle()
        }
        .disabled(playlist.memberIDs.isEmpty)
        .help("Manage offline copies of the entire playlist")
        .popover(isPresented: $showOptions) {
            let summary = OfflinePlaylistSummary(playlist: playlist, entries: model.entries)
            VStack(alignment: .leading, spacing: VSpace.control) {
                Text("Offline Copies").font(.headline)
                Text("\(summary.saved) of \(summary.total) saved for “\(playlist.name)”")
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                if active?.operation == .remove {
                    ProgressView("Removing copies…").controlSize(.small)
                } else if let transfer = active {
                    if transfer.total > 0 {
                        ProgressView(value: Double(transfer.completed), total: Double(transfer.total)) {
                            Text("Copying videos · \(transfer.completed) of \(transfer.total)")
                        }
                    } else { ProgressView("Preparing copies…").controlSize(.small) }
                    Button("Stop Copying") { model.work[.offlineCopies]?.cancel() }
                } else {
                    if summary.unavailable > 0 {
                        Text(summary.unavailable == 1 ? "1 video is unavailable to copy." :
                                "\(summary.unavailable) videos are unavailable to copy.")
                            .foregroundStyle(.secondary)
                    }
                    if summary.remaining > 0 {
                        Text("Additional space needed: \(ByteCountFormatter.string(fromByteCount: summary.additionalBytes, countStyle: .file))")
                            .foregroundStyle(.secondary)
                        Button("Save for Offline") { model.updateOfflineCopies(for: playlist, operation: .save) }
                            .disabled(transfer != nil)
                    }
                    if !playlist.offlineMemberIDs.isEmpty {
                        Button("Remove Offline Copies…", role: .destructive) { confirmRemoval = true }
                            .disabled(transfer != nil)
                    }
                }
            }
            .padding(VSpace.group)
            .frame(width: 290, alignment: .leading)
            .alert("Remove offline copies for “\(playlist.name)”?", isPresented: $confirmRemoval) {
                Button("Cancel", role: .cancel) {}
                Button("Remove Copies", role: .destructive) {
                    model.updateOfflineCopies(for: playlist, operation: .remove)
                }
            } message: { Text("Your original videos and playlist are kept. Copies saved for another playlist stay on this Mac.") }
        }
    }
}
