import SwiftUI
import ViewerooCore

struct PacanidoExportView: View {
    let model: LibraryModel
    let library: CatalogLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var connection: PacanidoConnection?
    @State private var writable: [PacanidoLibrary] = []
    @State private var selected: UUID?
    @State private var editingConnection = false
    @State private var reload = 0
    @State private var loading = true
    @State private var loadedRevision: Int?
    @State private var discoveryMessage: String?
    @State private var takeOwnership = false
    @State private var running = false
    @State private var status: String?
    @State private var report: PacanidoSyncReport?

    var body: some View {
        VStack(alignment: .leading, spacing: VSpace.group) {
            Text("Send Metadata to Pacanido").font(.title2.bold())
            Text("Update titles and descriptions and add studios, performers, tags and orientation from “\(library.name)”. Each file needs a unique matching hash and size.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(connection?.name ?? "Pacanido connection").font(.headline)
                Spacer()
                Button(connection == nil ? "Set Up Connection…" : "Edit Connection…") { editingConnection = true }
            }
            .disabled(running)
            if let connection {
                HStack {
                    Picker("Destination library", selection: Binding(get: { selected }, set: { id in
                        takeOwnership = false
                        selected = id
                        status = nil
                        report = nil
                        if let id {
                            model.rememberPacanidoDestination(server: connection.server.absoluteString,
                                                              library: id.uuidString.lowercased(), for: library.id)
                            discoveryMessage = nil
                        }
                    })) {
                        Text("Choose a library").tag(nil as UUID?).disabled(true)
                        ForEach(writable) { row in
                            let duplicate = writable.contains { $0.id != row.id && $0.name == row.name }
                            Text(duplicate ? "\(row.name) (\(row.id.uuidString))" : row.name)
                                .tag(Optional(row.id))
                        }
                    }
                    .disabled(writable.isEmpty || loading || running)
                    Button { reload += 1 } label: { Image(systemName: "arrow.clockwise") }
                        .help("Refresh libraries").accessibilityLabel("Refresh libraries")
                        .disabled(loading || running)
                }
                if let selected {
                    PacanidoScanSummary(connection: connection, id: selected)
                        .id(model.pacanidoConnectionRevision)
                }
            }
            if loading {
                HStack { ProgressView().controlSize(.small); Text("Loading libraries…") }
            }
            if let discoveryMessage {
                Text(discoveryMessage).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if selected != nil {
                Toggle("Take ownership of matched videos that need changes", isOn: $takeOwnership)
                    .disabled(running)
                if takeOwnership {
                    Text("The API key will own each affected video and all its versions. Existing artwork and unrelated metadata are kept. Locked videos are skipped.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let status {
                HStack {
                    if running { ProgressView().controlSize(.small) }
                    Text(status).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let report {
                Text("Unique file matches \(report.uniqueFileMatches) · Pacanido files with usable hashes \(report.remoteFilesWithHash)")
                    .monospacedDigit()
                Text("\(report.sent) sent · \(report.unchanged) unchanged · \(report.skipped) skipped · \(report.conflicts) conflicts · \(report.rejected) rejected")
                    .font(.callout).monospacedDigit()
                if report.missingLocalHash + report.noRemoteMatch + report.matchedWithoutMetadata > 0 {
                    Text("\(report.missingLocalHash) lacked a local hash, \(report.noRemoteMatch) had no matching Pacanido file, and \(report.matchedWithoutMetadata) matched but had no descriptive metadata.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if report.takenOver > 0 {
                    Text("Videos taken over: \(report.takenOver)").font(.callout).monospacedDigit()
                }
                if report.ownershipRequired > 0 || report.locked > 0 {
                    Text("Pacanido skipped \(report.ownershipRequired) changes that require ownership and \(report.locked) changes to locked videos.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                if running {
                    Button("Stop Transfer") { model.work[.pacanido]?.cancel() }
                } else {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Send Metadata", action: send)
                        .keyboardShortcut(.defaultAction)
                        .disabled(selected == nil || loadedRevision != model.pacanidoConnectionRevision || loading)
                }
            }
        }
        .padding(VSpace.section)
        .frame(width: 510)
        .interactiveDismissDisabled(running)
        .sheet(isPresented: $editingConnection) { PacanidoConnectionForm(model: model) }
        .task(id: [model.pacanidoConnectionRevision, reload]) { await discover() }
        .onDisappear {
            if running, model.libraryID == library.id { model.work[.pacanido]?.cancel() }
        }
    }

    private func discover() async {
        let revision = model.pacanidoConnectionRevision
        loading = true
        loadedRevision = nil
        takeOwnership = false
        selected = nil
        writable = []
        discoveryMessage = nil
        report = nil
        status = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            connection = try model.access.pacanidoConnection()
            guard let connection else {
                discoveryMessage = "Set up your server and API key once to choose a destination."
                return
            }
            let rows = try await PacanidoProvider(connection).libraries()
            try Task.checkCancellation()
            guard model.phase == .ready, model.libraryID == library.id,
                  model.pacanidoConnectionRevision == revision else { return }
            writable = rows.filter(\.writable)
            selected = model.pacanidoSelection(for: library.id, server: connection.server, writable: writable)
            loadedRevision = revision
            if writable.isEmpty {
                let reason = rows.isEmpty ? "This API key has no library access." : "This API key has read-only access."
                discoveryMessage = reason + " In Pacanido, grant the API key write access to the destination library. Then refresh the list."
            } else if selected == nil && !model.pacanidoDestination(for: library.id).isEmpty {
                discoveryMessage = "Your saved destination is unavailable on this connection. Choose a writable library."
            }
        } catch { if !Task.isCancelled { discoveryMessage = error.localizedDescription } }
    }

    private func send() {
        guard !running, model.phase == .ready, model.libraryID == library.id,
              let catalog = model.catalog, let connection, let selected,
              loadedRevision == model.pacanidoConnectionRevision,
              writable.contains(where: { $0.id == selected }) else { return }
        let stamp = model.work
        guard stamp[.pacanido] == nil else {
            status = "The previous transfer is still stopping."
            return
        }
        report = nil
        let client = PacanidoProvider(connection).library(selected)
        model.rememberPacanidoDestination(server: connection.server.absoluteString,
                                          library: selected.uuidString.lowercased(), for: library.id)
        let claimVideos = takeOwnership
        running = true
        status = "Checking the library…"
        stamp[.pacanido] = Task {
            defer {
                if model.work === stamp {
                    takeOwnership = false
                    running = false
                    stamp[.pacanido] = nil
                }
            }
            do {
                try await LibraryJobs.cacheMissingHashes(libraryID: library.id, catalog: catalog)
                let entries = try await catalog.pacanidoEntries(libraryID: library.id)
                try Task.checkCancellation()
                status = "Matching files and sending metadata…"
                let result = try await client.send(entries, takeOwnership: claimVideos) { partial in
                    await MainActor.run {
                        if model.work === stamp { report = partial }
                    }
                }
                guard model.work === stamp else { return }
                report = result
                if result.processed == 0 {
                    status = "This Vieweroo library is empty."
                } else if result.remoteFilesWithHash == 0 {
                    status = "Check that Pacanido has scanned the destination folder and calculated file hashes."
                } else if result.noRemoteMatch == result.processed {
                    status = "Check the selected libraries and the folder available to Pacanido."
                } else {
                    status = "Transfer complete."
                }
            } catch {
                guard model.work === stamp else { return }
                status = Task.isCancelled ? "Transfer stopped. You can run it again." : error.localizedDescription
            }
        }
    }
}

private struct PacanidoScanSummary: View {
    let connection: PacanidoConnection
    let id: UUID
    @State private var message = ""

    var body: some View {
        Text(message)
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .task(id: id) {
                message = "Checking scan status…"
                do {
                    let scan = try await PacanidoProvider(connection).scanStatus(for: id)
                    try Task.checkCancellation()
                    var lines = ["\(scan.files.availableWithOsHash) available with OSHash · \(scan.files.withoutOsHash) without OSHash · \(scan.files.missing) missing."]
                    if scan.folders.total == 0 { lines.append("Add a source folder in Pacanido.") }
                    if scan.folders.unreachable > 0 { lines.append("Offline folders: \(scan.folders.unreachable).") }
                    if scan.scanning { lines.append("Scan in progress.") }
                    if scan.processing.paused { lines.append("Processing paused.") }
                    message = lines.joined(separator: " ")
                } catch {
                    if !Task.isCancelled { message = "Scan status unavailable. " + error.localizedDescription }
                }
            }
    }
}
