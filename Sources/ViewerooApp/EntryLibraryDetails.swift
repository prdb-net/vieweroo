import AppKit
import SwiftUI
import ViewerooCore

struct EntryLibraryDetails: View {
    let model: LibraryModel
    let entry: CatalogEntry
    @State private var fileExpanded = true
    @State private var showEncoding = false
    @State private var choosingStudio: StudioSelection?
    @State private var matching = false
    @State private var matchError: String?
    @State private var deleting = false
    @State private var editingName = false
    @State private var basename = ""
    @State private var renameError: String?
    @State private var savingName = false
    @State private var matchExpanded: Bool
    @FocusState private var nameFocused: Bool

    init(model: LibraryModel, entry: CatalogEntry) {
        self.model = model
        self.entry = entry
        // Finding a title or a studio is the next step for a video that has none.
        _matchExpanded = State(initialValue: entry.match == nil)
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            VStack(alignment: .leading, spacing: 0) {
                titleHeader.fixedSize(horizontal: false, vertical: true)
                Divider()
                ScrollView { details }.frame(minHeight: 200, idealHeight: 200)
            }
            // An unusually long title can scroll with the actions in a compact inspector.
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    titleHeader
                    Divider()
                    details
                }
            }
        }
        .disabled(savingName)
        .sheet(item: $choosingStudio) { selection in
            StudioDirectoryView(model: model, libraryID: entry.libraryID, entry: entry, selection: selection)
        }
        .sheet(isPresented: $matching) { MatchView(model: model, entry: entry) }
        .alert("Remove this entry?", isPresented: $deleting) {
            Button("Cancel", role: .cancel) {}
            Button("Remove Entry", role: .destructive) {
                model.change("Entry removed") { try $0.deleteEntry(entry.id) }
            }
        } message: { Text("Its ratings, history, and playlist memberships will be deleted from this library.") }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: VSpace.group) {
            let playable = LibraryModel.cinemaPlayable(entry)
            playbackBanner
            HStack(spacing: VSpace.tight) {
                EntryReactions(model: model, entry: entry)
                Spacer(minLength: 0)
                PlaylistMenu(model: model, entryID: entry.id)
                    .labelStyle(.iconOnly).help("Add to Playlist")
            }
            if !playable {
                Label(!entry.mediaAvailable && entry.availability == .offline ? "Reconnect the source drive to play this video." :
                      !entry.mediaAvailable && entry.availability == .missing ? "This file is missing from its source folder." :
                      entry.playbackFailure ?? "Playback unavailable", systemImage: "exclamationmark.triangle")
                    .font(.callout)
            }
            if let description = entry.localDescription {
                Text(description).textSelection(.enabled)
            }
            EntryPerformers(model: model, entry: entry)
            if let match = entry.match {
                EntryPRDBMetadata(title: match, tagNames: model.prdbTagDirectory?.names ?? [:])
            }
            Divider()
            Picker("Orientation", selection: Binding(get: { entry.localOrientation }, set: { value in
                model.change("Orientation updated", entryIDs: [entry.id]) {
                    try $0.setLocalOrientation(entryID: entry.id, value: value)
                }
            })) {
                Text("Use PRDB Value (\((entry.match?.orientation ?? .unknown).label))")
                    .tag(nil as VideoOrientation?)
                ForEach(VideoOrientation.allCases, id: \.self) { value in
                    Text(value.label).tag(Optional(value))
                }
            }
            .pickerStyle(.menu)
            EntryTagEditor(model: model, entry: entry)
            Divider()
            EntryHistory(model: model, entry: entry)
            Divider()
            DisclosureGroup("File", isExpanded: $fileExpanded) { fileSection }
            Divider()
            DisclosureGroup("PRDB Match and Studio", isExpanded: $matchExpanded) {
                VStack(alignment: .leading, spacing: VSpace.group) {
                    matchSection
                    studioSection
                }.padding(.vertical, VSpace.tight)
            }
            if entry.availability != .available {
                Button("Remove Library Entry…", systemImage: "trash", role: .destructive) { deleting = true }
                    .labelStyle(.iconOnly).help("Remove Library Entry…")
            }
        }
        .padding(VSpace.group)
        .frame(maxWidth: .infinity, alignment: .leading)
        .disclosureGroupStyle(FullWidthDisclosureStyle())
    }

    private var titleHeader: some View {
        let studios = model.studioDirectory.browsingStudios(for: entry)
        return VStack(alignment: .leading, spacing: VSpace.tight) {
            HStack(alignment: .top, spacing: VSpace.tight) {
                Text(entry.title)
                    .font(.title.bold()).tracking(-0.4)
                    .textSelection(.enabled).accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Close Details", systemImage: "xmark.circle.fill", action: model.goBack)
                    .labelStyle(.iconOnly).buttonStyle(.plain)
                    .foregroundStyle(.secondary).font(.title3)
                    .help("Close details (Esc)")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: VSpace.control) {
                    studioLinks(studios)
                    mediaFacts
                }.fixedSize()
                VStack(alignment: .leading, spacing: VSpace.unit) {
                    studioLinks(studios)
                    mediaFacts
                }
            }
            .font(.callout)
            if model.shelf == .inbox, entry.inInbox {
                Button("Mark as Organized", systemImage: "checkmark") {
                    model.markOrganized(entry)
                }
                .keyboardShortcut(.return, modifiers: .command)
                .help("Mark as organized and review the next video (⌘Return)")
            }
            if studios.count == 1, let account = studios.first?.creator {
                CreatorProfileView(account: account).font(.callout)
            }
        }
        .padding(VSpace.group)
    }

    @ViewBuilder private func studioLinks(_ studios: [StudioOption]) -> some View {
        if studios.count == 1, let studio = studios.first {
            studioLink(studio)
        } else {
            Menu("\(studios.count) studios") {
                ForEach(studios) { studio in studioLink(studio) }
            }
        }
    }

    private var mediaFacts: some View {
        HStack(spacing: VSpace.tight) {
            if let quality = entry.videoInfo?.quality {
                Text(quality).font(.caption.weight(.semibold))
                    .padding(.horizontal, VSpace.unit)
                    .overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(.secondary) }
                    .accessibilityLabel("Video quality \(quality)")
            }
            if let duration = entry.duration {
                Label(clockLabel(duration), systemImage: "clock")
                    .monospacedDigit().accessibilityLabel("Duration \(clockLabel(duration))")
            }
        }
        .foregroundStyle(.secondary)
    }

    private var playbackBanner: some View {
        let playable = LibraryModel.cinemaPlayable(entry)
        let label = entry.resume > 0 ? "Resume at \(clockLabel(entry.resume))" : "Play"
        return ZStack(alignment: .bottomTrailing) {
            Button { model.play(entry) } label: {
                Color.black
                    .frame(height: 92)
                    .overlay {
                        Poster(model: model, entry: entry, scrubbable: false)
                            .aspectRatio(16 / 9, contentMode: .fill)
                    }
                    .clipped()
                    .overlay(alignment: .bottomLeading) {
                        Label(label, systemImage: "play.fill")
                            .font(.headline).monospacedDigit()
                            .foregroundStyle(.black)
                            .padding(.horizontal, VSpace.control).padding(.vertical, VSpace.unit + 2)
                            .background(.white, in: Capsule())
                            .padding(VSpace.tight)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: VSpace.tight, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: VSpace.tight, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .help(entry.resume > 0 ? "Resume in Cinema Mode" : "Play in Cinema Mode")

            Menu {
                if entry.resume > 0 {
                    Button("Play from Beginning") { model.play(entry, at: 0) }
                }
                Menu("Play on Display") { DisplayChoices { model.playOnDisplay(entry, screen: $0) } }
            } label: { Label("More playback options", systemImage: "ellipsis") }
            .labelStyle(.iconOnly).fixedSize().help("More playback options")
            .background(.background, in: Capsule())
            .padding(VSpace.tight)
        }
        .disabled(!playable)
    }

    private var fileSection: some View {
        VStack(alignment: .leading, spacing: VSpace.tight) {
            if !editingName {
                HStack {
                    Text(entry.filename).font(.headline).textSelection(.enabled).help(entry.path)
                    Spacer()
                    IconActionButton(.edit, "Rename File…", targetLabel: "Rename File “\(entry.filename)”") {
                        basename = entry.url.deletingPathExtension().lastPathComponent
                        editingName = true
                    }
                    .disabled(entry.availability != .available)
                }
            }
            if editingName {
                HStack {
                    TextField("File name", text: $basename)
                        .focused($nameFocused)
                        .onAppear { nameFocused = true }
                        .onSubmit(rename)
                    Text(".\(entry.url.pathExtension)").foregroundStyle(.secondary)
                }
                HStack {
                    Text(renameError ?? "Renames the file in its current folder.")
                        .font(.callout).foregroundStyle(renameError == nil ? Color.secondary : Color.red)
                    Spacer()
                    Button("Cancel") { editingName = false; renameError = nil }
                    Button("Rename", action: rename)
                        .disabled(basename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            if entry.offlineURL != nil {
                Label("Offline copy saved on this Mac", systemImage: "internaldrive")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text(entry.url.deletingLastPathComponent().path(percentEncoded: false))
                .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .textSelection(.enabled).help(entry.path)
            HStack(spacing: VSpace.tight) {
                Button("Show in Finder", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([entry.url])
                }
                .labelStyle(.iconOnly).help("Show in Finder")
                .disabled(entry.availability != .available)
                Button("Video Encoding", systemImage: "info.circle") { showEncoding.toggle() }
                    .labelStyle(.iconOnly).help("Video Encoding")
                    .popover(isPresented: $showEncoding, arrowEdge: .bottom) {
                        encoding
                    }
                if entry.availability != .available {
                    Text(entry.availability == .offline ? "Source offline" : "File missing")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(.top, VSpace.unit)
        }
    }

    private var encoding: some View {
        VStack(alignment: .leading, spacing: VSpace.control) {
            HStack {
                Text("Video Encoding").font(.headline)
                Spacer()
                Button("Close", systemImage: "xmark.circle.fill") { showEncoding = false }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                    .keyboardShortcut(.cancelAction).help("Close")
            }
            Grid(alignment: .leading, horizontalSpacing: VSpace.section, verticalSpacing: VSpace.tight) {
                if let info = entry.videoInfo {
                    if let container = info.container { property("Container", container) }
                    else { property("File type", entry.url.pathExtension.uppercased()) }
                    property("Video codec", info.codec)
                    property("Encoded size", "\(info.width) × \(info.height) px")
                    if let fps = info.frameRate {
                        property("Frame rate", "\(fps.formatted(.number.precision(.fractionLength(0...3)))) fps")
                    }
                } else {
                    property("File type", entry.url.pathExtension.uppercased())
                    property("Video track", "No encoding information available")
                }
                property("File size", ByteCountFormatter.string(fromByteCount: entry.fileSize, countStyle: .file))
            }
        }
        .fixedSize()
        .padding(VSpace.group)
    }

    private func property(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    private func studioLink(_ studio: StudioOption) -> some View {
        Button(studio.name) {
            model.browse(.studio(studio.name, siteID: studio.siteID), from: .studio(studio.name, siteID: studio.siteID))
        }.buttonStyle(.link)
    }

    private var studioSection: some View {
        VStack(alignment: .leading, spacing: VSpace.tight) {
            HStack {
                Text("Studios").font(.headline)
                Spacer()
                IconActionButton(.edit, "Choose Primary Studio…") { choosingStudio = .primary }
                IconActionButton(.add, "Add Studio…") { choosingStudio = .additional }
            }

            let directory = model.studioDirectory
            let primaryID = directory.studio(for: entry).id
            let additions = Set(entry.additionalStudios.map { directory.resolve(name: $0.name, siteID: $0.siteID).id })
            ForEach(directory.browsingStudios(for: entry)) { studio in
                HStack(spacing: VSpace.tight) {
                    if additions.contains(studio.id) || (studio.id == primaryID && entry.manualStudio != nil) {
                        MetadataChip(name: studio.name, removeLabel: "Remove studio \(studio.name)") {
                            model.change("Studio assignment removed") { try $0.removeStudio(entryID: entry.id, studioID: studio.id) }
                        }
                    } else {
                        MetadataChip(name: studio.name)
                    }
                    if studio.id == primaryID {
                        Text(entry.manualStudio == nil ? "Automatic" : "Primary").font(.callout).foregroundStyle(.secondary)
                    }
                    if let account = studio.creator { CreatorProfileView(account: account) }
                }
            }
        }
    }

    private var matchSection: some View {
        VStack(alignment: .leading, spacing: VSpace.tight) {
            HStack {
                Text("PRDB title").font(.headline)
                Spacer()
                Button(entry.match == nil ? "Find Match…" : "Correct Match…", systemImage: "magnifyingglass") {
                    matchError = nil
                    matching = true
                }
                .labelStyle(.iconOnly).help(entry.match == nil ? "Find Match…" : "Correct Match…")
                if entry.match != nil {
                    Button("Remove Match", systemImage: "minus.circle") {
                        matchError = nil
                        model.change("Title match removed", onFailure: { matchError = $0 }) {
                            try $0.confirmMatch(entryID: entry.id, title: nil)
                        }
                    }
                    .labelStyle(.iconOnly)
                    .help("Unlink the PRDB title and keep this video unmatched until you choose a title.")
                }
            }
            if let match = entry.match {
                Text(match.title).textSelection(.enabled)
                Text(entry.confirmed ? "Confirmed match" : "Matched by file hash")
                    .font(.callout).foregroundStyle(.secondary)
            } else if entry.confirmed {
                Text("No title linked").foregroundStyle(.secondary)
                Text("Automatic title matching is off for this video.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text(entry.hasCandidates ? "Suggested titles available" : "No title linked")
                    .foregroundStyle(.secondary)
            }
            if let matchError { Text(matchError).font(.callout).foregroundStyle(.red) }
        }
    }

    private func rename() {
        guard !savingName else { return }
        savingName = true
        Task {
            do {
                try await model.renameFile(entry, basename: basename)
                editingName = false
                renameError = nil
            } catch { renameError = error.localizedDescription }
            savingName = false
        }
    }
}
