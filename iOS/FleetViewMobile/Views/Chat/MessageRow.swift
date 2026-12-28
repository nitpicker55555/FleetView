import FleetViewClient
import SwiftUI

/// One message of the transcript, drawn the way the web chat draws it (WebDashboardPage.swift's
/// `msgHTML` is the reference): text as Markdown, tool calls as compact rows by `cat` that expand
/// on tap (the full body is fetched lazily), edits as a +N −M diff, thinking collapsed, compact
/// markers as dividers, images inline from `/conversation/image`.
struct MessageRow: View {
    let chat: ChatStore
    let msg: ConvMsg
    @State private var open = false
    @State private var fullImage: UIImage?
    /// The message text rendered as Markdown, once when the row is created.
    private let rendered: AttributedString

    init(chat: ChatStore, msg: ConvMsg) {
        self.chat = chat
        self.msg = msg
        _open = State(initialValue: false)
        _fullImage = State(initialValue: nil)
        rendered = Self.markdown(msg.text)
    }

    /// The fully-expanded message (lazy rows resolve to this on tap).
    private var full: ConvMsg { chat.body(for: msg) }

    var body: some View {
        content
            .onAppear {
                // An expanded row that scrolled back in keeps its body.
                if let at = msg.at, chat.expanded.contains(at) { open = true }
            }
            .fullScreenCover(isPresented: Binding(get: { fullImage != nil }, set: { if !$0 { fullImage = nil } })) {
                if let ui = fullImage {
                    ZStack {
                        Color.black.ignoresSafeArea()
                        Image(uiImage: ui).resizable().scaledToFit().ignoresSafeArea()
                    }
                    .onTapGesture { fullImage = nil }
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        switch msg.kind {
        case "compact": compact
        case "thinking": thinking
        case "tool": tool
        default: text
        }
    }

    // MARK: - Kinds

    private var compact: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Rectangle().fill(.secondary.opacity(0.4)).frame(height: 1)
                Label(compactText, systemImage: "fold.vertical").font(.caption2).foregroundStyle(.secondary)
                Rectangle().fill(.secondary.opacity(0.4)).frame(height: 1)
            }
            if open, !msg.text.isEmpty {
                Text(rendered).font(.footnote).foregroundStyle(.secondary)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation { open.toggle() } }
    }

    private var compactText: String {
        var parts = [msg.trigger == "auto" ? "Context compacted (auto)" : msg.trigger == "manual" ? "Context compacted" : "Context compacted"]
        if let tokens = msg.tokens { parts.append("\(CardRow.tokens(tokens)) tokens before") }
        return parts.joined(separator: " · ")
    }

    private var thinking: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "lightbulb").font(.caption)
                Text("Thinking").font(.caption.weight(.medium))
                Spacer()
                Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption2)
            }
            .foregroundStyle(.secondary)
            if open {
                Text(msg.text).font(.footnote).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onTapGesture { withAnimation { open.toggle() } }
    }

    private var tool: some View {
        let m = full
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if m.pending {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: Self.toolIcon(m.cat)).foregroundStyle(m.ok == false ? .red : .secondary)
                }
                Text(m.tool ?? "tool").font(.subheadline.weight(.semibold))
                Text(m.text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if let stat = Self.stat(of: m) {
                    HStack(spacing: 2) {
                        if stat.0 > 0 { Text("+\(stat.0)").foregroundStyle(.green) }
                        if stat.1 > 0 { Text("−\(stat.1)").foregroundStyle(.red) }
                    }
                    .font(.caption2.monospacedDigit())
                }
                if m.ok == false { Image(systemName: "xmark.circle.fill").foregroundStyle(.red).font(.caption) }
                Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
            images(of: m)
            if open { toolBody(m) }
        }
        .padding(10)
        .background((m.ok == false ? Color.red : Color.blue).opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            if m.pending { RoundedRectangle(cornerRadius: 10).stroke(.blue.opacity(0.4)) }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation { open.toggle() }
            if open { chat.expand(msg) }
        }
    }

    @ViewBuilder
    private func toolBody(_ m: ConvMsg) -> some View {
        if chat.isExpanding(m) {
            HStack { ProgressView().controlSize(.small) }
        } else if let edits = m.edits, !edits.isEmpty {
            diff(edits: edits)
        } else if let patch = m.patch {
            patchView(patch)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if let detail = m.detail, !detail.isEmpty {
                    Text("Input").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(detail).font(.footnote.monospaced()).textSelection(.enabled)
                }
                if let output = m.output, !output.isEmpty {
                    Text("Output").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(output).font(.footnote.monospaced()).textSelection(.enabled)
                        .lineLimit(40)
                }
            }
        }
    }

    private var text: some View {
        let user = msg.role == "user"
        return VStack(alignment: user ? .trailing : .leading, spacing: 4) {
            if msg.sub { Text("subagent").font(.caption2).foregroundStyle(.purple) }
            if msg.queued { Text("queued").font(.caption2).foregroundStyle(.secondary) }
            if !msg.text.isEmpty || msg.images?.isEmpty != false {
                Text(rendered).font(.body)
                    .textSelection(.enabled)
                    .padding(10)
                    .background(user ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 12))
            }
            images(of: msg)
            if let ts = msg.ts { Text(Self.hhmm(ts)).font(.caption2).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: user ? .trailing : .leading)
        .contextMenu {
            Button {
                UIPasteboard.general.string = msg.text
            } label: { Label("Copy", systemImage: "doc.on.doc") }
            if user, !msg.queued, !msg.sub, let at = msg.at {
                Button {
                    Task { _ = await chat.rewind(text: msg.text, at: at) }
                } label: { Label("Rewind to before this", systemImage: "arrow.uturn.backward") }
            }
        }
    }

    @ViewBuilder
    private func images(of m: ConvMsg) -> some View {
        if let imgs = m.images, !imgs.isEmpty {
            HStack(spacing: 6) {
                ForEach(Array(imgs.enumerated()), id: \.offset) { _, im in
                    if let ui = chat.image(for: im) {
                        Image(uiImage: ui)
                            .resizable().scaledToFit()
                            .frame(maxWidth: 140, maxHeight: 140)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .onTapGesture { fullImage = ui }
                    } else {
                        RoundedRectangle(cornerRadius: 8).fill(.secondary.opacity(0.15))
                            .frame(width: 80, height: 80)
                            .overlay { ProgressView().controlSize(.small) }
                            .onAppear { chat.loadImage(im) }
                    }
                }
            }
        }
    }

    // MARK: - Diffs

    private func diff(edits: [ConvEdit]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(edits.enumerated()), id: \.offset) { i, e in
                if edits.count > 1 {
                    Text("Edit \(i + 1)").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 4)
                }
                ForEach(Array(Self.diffRows(old: e.old, new: e.new).enumerated()), id: \.offset) { _, row in
                    switch row {
                    case .ctx(let l): Text("  " + l).font(.footnote.monospaced()).foregroundStyle(.secondary)
                    case .add(let l): Text("+ " + l).font(.footnote.monospaced()).foregroundStyle(.green)
                    case .del(let l): Text("- " + l).font(.footnote.monospaced()).foregroundStyle(.red)
                    case .gap(let n): Text("… \(n) unchanged").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .textSelection(.enabled)
    }

    private func patchView(_ patch: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(patch.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                let l = String(line)
                if l.hasPrefix("+") { Text(l).font(.footnote.monospaced()).foregroundStyle(.green) }
                else if l.hasPrefix("-") { Text(l).font(.footnote.monospaced()).foregroundStyle(.red) }
                else if l.hasPrefix("***") || l.hasPrefix("@@") { Text(l).font(.footnote.monospaced()).foregroundStyle(.blue) }
                else { Text(l).font(.footnote.monospaced()).foregroundStyle(.secondary) }
            }
        }
    }

    // MARK: - Helpers

    /// The message as it was written: Markdown rendered, the way the web chat's `md()` renders it —
    /// agents answer in Markdown, and raw `**` and backticks are unreadable. Foundation's parser
    /// collapses soft line breaks into spaces, so outside code fences every newline is made a hard
    /// break (two trailing spaces) first; the web keeps the same lines as `<br>`.
    static func markdown(_ raw: String) -> AttributedString {
        let parts = raw.split(separator: "```", omittingEmptySubsequences: false)
        var src = ""
        for (i, p) in parts.enumerated() {
            src += i % 2 == 0 ? String(p).replacingOccurrences(of: "\n", with: "  \n") : String(p)
            if i < parts.count - 1 { src += "```" }
        }
        return (try? AttributedString(markdown: src,
                                       options: .init(failurePolicy: .returnPartiallyParsedIfPossible)))
            ?? AttributedString(raw)
    }

    static func toolIcon(_ cat: String?) -> String {
        switch cat {
        case "terminal": return "terminal"
        case "edit": return "pencil"
        case "read": return "doc.text"
        case "search": return "magnifyingglass"
        case "web": return "globe"
        case "task": return "bolt"
        default: return "circle.dotted"
        }
    }

    /// The +added/−removed a collapsed row shows: the message's own `stat`, else counted from the
    /// edits/patch it carries.
    static func stat(of m: ConvMsg) -> (Int, Int)? {
        if let s = m.stat, (s.count > 0 && s[0] > 0) || (s.count > 1 && s[1] > 0) {
            return (s.count > 0 ? s[0] : 0, s.count > 1 ? s[1] : 0)
        }
        if let edits = m.edits {
            var add = 0, del = 0
            for e in edits {
                for row in diffRows(old: e.old, new: e.new) {
                    if case .add = row { add += 1 } else if case .del = row { del += 1 }
                }
            }
            if add > 0 || del > 0 { return (add, del) }
        }
        if let patch = m.patch {
            let add = patch.split(separator: "\n").filter { $0.hasPrefix("+") }.count
            let del = patch.split(separator: "\n").filter { $0.hasPrefix("-") }.count
            if add > 0 || del > 0 { return (add, del) }
        }
        return nil
    }

    enum DiffRow {
        case ctx(String), add(String), del(String), gap(Int)
    }

    /// A line diff with the unchanged runs collapsed to a gap — the web keeps two lines of context
    /// around each change; here the same, so a big edit does not flood the phone.
    static func diffRows(old: String, new: String) -> [DiffRow] {
        let a = old.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let b = new.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard a.count <= 400, b.count <= 400 else {
            return a.map { DiffRow.del($0) } + b.map { DiffRow.add($0) }
        }
        // LCS table, bottom-up.
        var dp = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                dp[i][j] = a[i] == b[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        var raw: [DiffRow] = []
        var i = 0, j = 0
        while i < a.count, j < b.count {
            if a[i] == b[j] { raw.append(.ctx(a[i])); i += 1; j += 1 }
            else if dp[i + 1][j] >= dp[i][j + 1] { raw.append(.del(a[i])); i += 1 }
            else { raw.append(.add(b[j])); j += 1 }
        }
        while i < a.count { raw.append(.del(a[i])); i += 1 }
        while j < b.count { raw.append(.add(b[j])); j += 1 }
        // Collapse unchanged runs longer than 4 lines (two of context each side) into a gap.
        var out: [DiffRow] = []
        var idx = 0
        while idx < raw.count {
            if case .ctx = raw[idx] {
                var end = idx
                while end < raw.count, case .ctx = raw[end] { end += 1 }
                let n = end - idx
                if n > 4 {
                    out.append(contentsOf: raw[idx ..< idx + 2])
                    out.append(.gap(n - 4))
                    out.append(contentsOf: raw[end - 2 ..< end])
                } else {
                    out.append(contentsOf: raw[idx ..< end])
                }
                idx = end
            } else {
                out.append(raw[idx]); idx += 1
            }
        }
        return out
    }

    static func hhmm(_ iso: String) -> String {
        let f = ISO8601DateFormatter()
        guard let d = f.date(from: iso) else { return "" }
        let out = DateFormatter()
        out.dateFormat = "HH:mm"
        return out.string(from: d)
    }
}

extension ConvMsg {
    /// A stable-ish identity for list rows (positions when the server sends them).
    var rowId: String {
        if let at { return "\(at)|\(kind)|\(tool ?? "")|\(ts ?? "")" }
        return "\(kind)|\(tool ?? "")|\(text)"
    }
}
