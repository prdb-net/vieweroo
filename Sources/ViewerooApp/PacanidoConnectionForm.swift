import SwiftUI
import ViewerooCore

struct PacanidoConnectionForm: View {
    let model: LibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var saved: PacanidoConnection?
    @State private var name = ""
    @State private var server = ""
    @State private var key = ""
    @State private var checking = false
    @State private var error: String?

    private var sameServer: Bool {
        guard let saved else { return false }
        return (try? PacanidoConnection.serverURL(server)) == saved.server
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VSpace.group) {
            Text("Pacanido Connection").font(.title2.bold())
            Text("Vieweroo saves this connection on this Mac for all libraries.")
                .foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: VSpace.control, verticalSpacing: VSpace.tight) {
                GridRow {
                    Text("Server URL")
                    TextField("https://pacanido.example", text: $server)
                        .accessibilityLabel("Pacanido server URL")
                }
                GridRow {
                    Text("Name")
                    TextField("Server name (optional)", text: $name)
                        .accessibilityLabel("Connection name")
                }
                GridRow {
                    Text("Provider key")
                    SecureField(sameServer ? "Use saved key" : "Pacanido provider key", text: $key)
                        .accessibilityLabel("Pacanido provider key")
                }
            }
            .disabled(checking)
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                if saved != nil {
                    Button("Disconnect", role: .destructive) {
                        do { try model.setPacanidoConnection(nil); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }.disabled(checking)
                }
                if checking { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Verify and Save") { error = nil; checking = true }
                    .keyboardShortcut(.defaultAction)
                    .disabled(checking || server.isEmpty || (!sameServer && key.isEmpty))
            }
        }
        .padding(VSpace.section).frame(width: 440)
        .onAppear {
            do {
                saved = try model.access.pacanidoConnection()
                name = saved?.name ?? ""
                server = saved?.server.absoluteString ?? model.suggestedPacanidoServer
            } catch { self.error = error.localizedDescription }
        }
        .task(id: checking) {
            guard checking else { return }
            defer { checking = false }
            let revision = model.pacanidoConnectionRevision
            do {
                let connection: PacanidoConnection
                if key.isEmpty, sameServer, let saved {
                    connection = try saved.renamed(name)
                } else {
                    connection = try PacanidoConnection(name: name, server: server, providerKey: key)
                }
                _ = try await PacanidoProvider(connection).libraries()
                try Task.checkCancellation()
                guard model.phase == .ready, model.pacanidoConnectionRevision == revision else { return }
                try model.setPacanidoConnection(connection)
                dismiss()
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
