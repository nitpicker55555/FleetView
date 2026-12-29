import FleetViewClient
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The composer under the transcript: multi-line text (the keyboard's dictation key works in it),
/// the quick commands (`notes`) as chips, photo/file attachments uploaded to the Mac with their path
/// inserted, the options as buttons when the agent is asking, a run bar with Stop while it works, and
/// the cut-off prompt offered back after an Escape.
///
/// Send goes out as `POST /type` with `wait=1&nonce=` — the outcome (typed/submitted/stuck) is shown
/// under the message by the chat, and a retry carries the same nonce so the Mac never types twice.
struct Composer: View {
    @Bindable var chat: ChatStore
    let board: BoardStore
    @State private var photo: PhotosPickerItem?
    @State private var doc: URL?
    @State private var uploading = false
    @State private var error: String?
    @FocusState private var focused: Bool

    private var notes: [WebSnapshot.NoteJ] { board.snapshot?.notes ?? [] }

    var body: some View {
        VStack(spacing: 8) {
            if !chat.options.isEmpty { optionsBar }
            if chat.working || chat.pendingTool != nil { runBar }
            if let cut = chat.cut { cutBar(cut) }
            if !notes.isEmpty { notesChips }
            HStack(alignment: .bottom, spacing: 8) {
                TextEditor(text: $chat.draft)
                    .font(.body)
                    .focused($focused)
                    .frame(minHeight: 36, maxHeight: 140)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                VStack(spacing: 6) {
                    PhotosPicker(selection: $photo, matching: .images) {
                        Image(systemName: "photo")
                    }
                    .buttonStyle(.borderless)
                    DocumentPicker(types: [.item], onPick: { doc = $0 })
                }
                .font(.title3).foregroundStyle(.tint)
                sendButton
            }
            if uploading { ProgressView().controlSize(.small) }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
        .onChange(of: photo) { if let p = photo { Task { await attach(p) } } }
        .onChange(of: doc) { if let d = doc { Task { await attach(d) } } }
    }

    // MARK: - Pieces

    /// The agent is blocked on a decision: real buttons instead of guessing a digit.
    private var optionsBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let q = chat.question, !q.isEmpty {
                Text(q).font(.caption).foregroundStyle(.primary).lineLimit(3)
            }
            if let pt = chat.pendingTool {
                Text(pt + (chat.pendingText.map { " · \($0)" } ?? ""))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack(spacing: 8) {
                ForEach(chat.options, id: \.n) { o in
                    Button("\(o.n). \(o.label)") { chat.choose(o) }
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.orange.opacity(0.15), in: Capsule())
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var runBar: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(chat.pendingTool.map { "\($0)" } ?? "Working")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            Button { chat.stop() } label: {
                Label("Stop", systemImage: "stop.fill").font(.caption.weight(.semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.red, in: Capsule())
        }
    }

    /// A prompt an Escape cut off before it was answered: put it back to edit and resend, or let go.
    private func cutBar(_ cut: String) -> some View {
        HStack(spacing: 8) {
            (Text("Interrupted — not sent: ") + Text(cut).font(.caption.weight(.medium)))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            Button("Put back") { chat.putBackCut(); focused = true }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.secondary.opacity(0.2), in: Capsule())
            Button { chat.dismissCut() } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
        }
    }

    /// Quick commands from the Mac's Notes — appended, never replacing what is typed.
    private var notesChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(notes) { n in
                    Button {
                        let pad = chat.draft.isEmpty || chat.draft.hasSuffix(" ") ? "" : " "
                        chat.draft += pad + n.text
                        focused = true
                    } label: {
                        Text(n.text).font(.caption).lineLimit(1)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(.secondary.opacity(0.15), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sendButton: some View {
        Button {
            if chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, chat.working {
                chat.stop()         // an empty box while the agent works means Stop
            } else {
                chat.send(chat.draft)
                focused = false
            }
        } label: {
            Image(systemName: chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && chat.working
                  ? "stop.fill" : "arrow.up.circle.fill")
                .font(.title2)
                .foregroundStyle(chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && chat.working
                                 ? .red : .primary)
        }
        .buttonStyle(.plain)
        .disabled(uploading)
    }

    // MARK: - Attachments

    private func attach(_ item: PhotosPickerItem) async {
        uploading = true; error = nil
        defer { uploading = false; photo = nil }
        guard let data = try? await item.loadTransferable(type: Data.self) else {
            error = "Could not read that photo."
            return
        }
        let name = "photo.\(Self.imageExt(item))"
        await upload(name: name, data: data)
    }

    private func attach(_ url: URL) async {
        uploading = true; error = nil
        defer { uploading = false; doc = nil }
        guard url.startAccessingSecurityScopedResource() else { error = "Could not open that file."; return }
        defer { url.stopAccessingSecurityScopedResource() }
        guard let data = try? Data(contentsOf: url) else { error = "Could not read that file."; return }
        await upload(name: url.lastPathComponent, data: data)
    }

    private func upload(name: String, data: Data) async {
        do {
            let reply = try await chat.upload(name: name, data)
            let pad = chat.draft.isEmpty || chat.draft.hasSuffix(" ") ? "" : " "
            chat.draft += pad + reply.path + " "
            focused = true
        } catch {
            self.error = "Upload failed: \(String(describing: error).prefix(80))"
        }
    }

    private static func imageExt(_ item: PhotosPickerItem) -> String {
        item.supportedContentTypes.first?.preferredFilenameExtension?.lowercased() ?? "jpg"
    }
}

/// A document picker wearing a paperclip label.
private struct DocumentPicker: View {
    let types: [UTType]
    var onPick: (URL) -> Void
    @State private var show = false

    var body: some View {
        Button { show = true } label: { Image(systemName: "paperclip") }
            .buttonStyle(.borderless)
            .fileImporter(isPresented: $show, allowedContentTypes: types) { result in
                if case .success(let url) = result { onPick(url) }
            }
    }
}
