import FleetViewClient
import QuickLook
import SwiftUI

/// The Files tab: the outbox (what agents handed over, `/files` + Quick Look + share-out) and the
/// project browser (drill from a project root with `/browse`; text files open in `/read`, markdown
/// edits go back with `/save` and its version check).
struct FilesView: View {
    let board: BoardStore
    @State private var files: FilesStore
    /// Navigation path of directory paths; the root of the stack is the projects list.
    @State private var stack: [String] = []

    init(board: BoardStore) {
        self.board = board
        _files = State(initialValue: FilesStore(board: board))
    }

    var body: some View {
        NavigationStack(path: $stack) {
            List {
                outboxSection
                projectsSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Files")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { path in
                BrowserView(board: board, files: files, path: path)
            }
            .task { files.reloadOutbox() }
            .refreshable { files.reloadOutbox() }
            // The stream's `files` doorbell: the outbox directory changed on the Mac.
            .onChange(of: board.lastFilesRing) { _, _ in files.reloadOutbox() }
            .onAppear { FilesStore.markSeen(board) }
        }
    }

    // MARK: - Outbox

    private var outboxSection: some View {
        Section {
            if let err = files.error { Text(err).font(.caption).foregroundStyle(.red) }
            if files.outbox.isEmpty && files.error == nil {
                Text("Nothing handed over yet — agents drop files here with `fleetview-send`.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(files.outbox) { f in
                OutboxRow(board: board, files: files, file: f)
            }
        } header: {
            HStack {
                Text("Outbox")
                if FilesStore.unseen(board) {
                    Circle().fill(.blue).frame(width: 7, height: 7)
                }
            }
        }
    }

    // MARK: - Projects

    private var projectsSection: some View {
        Section("Projects on the Mac") {
            ForEach(files.roots) { p in
                NavigationLink(value: p.path) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.name).font(.body.weight(.medium))
                        Text(p.path).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
    }
}

/// One outbox row: tap to preview (Quick Look), share button to send it out of the app.
private struct OutboxRow: View {
    let board: BoardStore
    let files: FilesStore
    let file: OutboxFile
    @State private var preview: URL?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "doc.fill").foregroundStyle(.secondary)
                Text(file.name).font(.body.weight(.medium)).lineLimit(1)
                Spacer()
                if let url = preview {
                    ShareLink(item: url)
                }
                Button {
                    Task {
                        do { preview = try await files.fetch(file) }
                        catch { self.error = String(describing: error) }
                    }
                } label: { Image(systemName: "eye") }
                .buttonStyle(.plain)
            }
            HStack(spacing: 8) {
                Text(ByteCountFormatter.string(fromByteCount: Int64(file.bytes), countStyle: .file))
                if let from = file.from, !from.isEmpty { Text("from \(from)").lineLimit(1) }
                Text(file.ts).lineLimit(1)
            }
            .font(.caption).foregroundStyle(.secondary)
            if let note = file.note, !note.isEmpty {
                Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if let e = error { Text(e).font(.caption).foregroundStyle(.red) }
        }
        .sheet(item: Binding(get: { preview.map(PreviewItem.init) }, set: { preview = $0?.url })) { item in
            PreviewSheet(url: item.url)
        }
    }

    private struct PreviewItem: Identifiable { let url: URL; var id: String { url.absoluteString } }
}

/// One directory of the project browser. Directories push the next path; files open — markdown
/// in the editor, anything else in Quick Look with a share button.
private struct BrowserView: View {
    let board: BoardStore
    let files: FilesStore
    let path: String
    @State private var listing: BrowseListing?
    @State private var error: String?
    @State private var edit: EditTarget?
    @State private var preview: URL?

    private struct EditTarget: Identifiable {
        let path: String
        var id: String { path }
    }

    var body: some View {
        List {
            if let err = error { Section { Text(err).font(.caption).foregroundStyle(.red) } }
            if let l = listing {
                if l.truncated {
                    Section { Text("Showing the first 3000 entries — the Mac caps the listing.")
                        .font(.footnote).foregroundStyle(.secondary) }
                }
                Section {
                    ForEach(l.entries) { e in
                        if e.dir {
                            NavigationLink(value: path + "/" + e.name) {
                                Label(e.name, systemImage: "folder")
                            }
                        } else {
                            Button {
                                Task {
                                    do {
                                        let r = try await files.read(path + "/" + e.name)
                                        if r.editable == "1", r.text != nil {
                                            edit = EditTarget(path: path + "/" + e.name)
                                        } else {
                                            preview = try writeTemp(r, name: e.name)
                                        }
                                    } catch { self.error = String(describing: error) }
                                }
                            } label: {
                                Label(e.name, systemImage: Self.isMarkdown(e.name) ? "doc.text" : "doc")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else if error == nil {
                ContentUnavailableView("Loading", systemImage: "hourglass")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle((path as NSString).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load(refresh: true) }
        .sheet(item: $edit) { t in
            NavigationStack { EditorView(files: files, path: t.path) }
        }
        .sheet(item: Binding(get: { preview.map(PreviewItem.init) }, set: { preview = $0?.url })) { item in
            PreviewSheet(url: item.url)
        }
    }

    private func load(refresh: Bool = false) async {
        do { listing = try await files.browse(path, refresh: refresh); error = nil }
        catch { self.error = String(describing: error) }
    }

    private static func isMarkdown(_ name: String) -> Bool {
        ["md", "markdown"].contains((name as NSString).pathExtension.lowercased())
    }

    private func writeTemp(_ r: FileRead, name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension((name as NSString).pathExtension)
        try r.data.write(to: url)
        return url
    }

    private struct PreviewItem: Identifiable { let url: URL; var id: String { url.absoluteString } }
}

/// A markdown file open for editing: `/read` gave the text and the version (`X-FV-Version`);
/// saving quotes it as `base`, and a 409 means it changed on the Mac meanwhile — then offer to
/// overwrite.
private struct EditorView: View {
    let files: FilesStore
    let path: String
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var version: String?
    @State private var error: String?
    @State private var conflict: SaveReply?
    @State private var saved = false

    var body: some View {
        VStack(spacing: 0) {
            if let err = error { Text(err).font(.caption).foregroundStyle(.red).padding(.horizontal) }
            TextEditor(text: $text)
                .font(.footnote.monospaced())
                .padding(.horizontal, 4)
            if saved {
                Text("saved").font(.caption).foregroundStyle(.green).padding(.vertical, 4)
            }
        }
        .navigationTitle((path as NSString).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { Task { await save(force: false) } }
                    .disabled(text.isEmpty && version == nil)
            }
            ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
        }
        .task {
            do {
                let r = try await files.read(path)
                text = r.text ?? ""
                version = r.version
            } catch let e { error = String(describing: e) }
        }
        .alert("Changed on the Mac", isPresented: Binding(get: { conflict != nil }, set: { if !$0 { conflict = nil } })) {
            Button("Overwrite") { Task { await save(force: true) } }
            Button("Keep theirs", role: .cancel) { conflict = nil }
        } message: {
            Text("This file changed on the Mac since it was opened here (version \(conflict?.version ?? "?")).")
        }
    }

    private func save(force: Bool) async {
        do {
            let r = try await files.save(path, base: version, text: text, force: force)
            version = r.version
            saved = true
            error = nil
        } catch APIClient.Failure.saveConflict(let reply) {
            conflict = reply
        } catch {
            self.error = String(describing: error)
        }
    }
}

/// Quick Look for one downloaded file.
private struct PreviewSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let c = QLPreviewController()
        c.dataSource = context.coordinator
        return c
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as QLPreviewItem
        }
    }
}
