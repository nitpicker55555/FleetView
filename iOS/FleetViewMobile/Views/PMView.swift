import FleetViewClient
import SwiftUI

/// The PM tab: the project manager's own chat plus its side-question threads (`/manager*`). The
/// web shows the same two things in the PM dock (`/?dock=pm`) and the thread drawer.
///
/// The Chat segment reuses `ChatView` on the PM card's id — it is a card like any other. The
/// Threads segment lists `/manager`'s threads and opens one's turns with an ask box
/// (`/manager/thread`, `/manager/ask`). Reloads on the stream's `pm` doorbell.
struct PMView: View {
    let board: BoardStore
    @State private var pm: PMStore
    @State private var segment: Segment = .chat
    @State private var openThread: PMThread?

    private enum Segment: String, CaseIterable { case chat = "Chat", threads = "Threads" }

    init(board: BoardStore) {
        self.board = board
        _pm = State(initialValue: PMStore(board: board))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $segment) {
                    ForEach(Segment.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal).padding(.vertical, 6)
                switch segment {
                case .chat: chat
                case .threads: threads
                }
            }
            .navigationTitle("PM")
            .navigationBarTitleDisplayMode(.inline)
            .task { pm.reload() }
            .refreshable { pm.reload() }
            // The stream's `pm` doorbell: the PM's inbox.jsonl changed on the Mac.
            .onChange(of: board.lastPMRing) { _, _ in pm.reload() }
            .onAppear { PMStore.markSeen(board) }
            .sheet(item: $openThread) { t in
                NavigationStack { ThreadView(board: board, pm: pm, key: t.key) }
            }
        }
    }

    @ViewBuilder
    private var chat: some View {
        if let id = pm.pmId {
            ChatView(board: board, termId: id)
        } else if pm.summary?.enabled == true {
            ContentUnavailableView("PM starting", systemImage: "hourglass",
                                   description: Text("The project manager card is coming up on the Mac."))
                .onAppear { if pm.summary == nil { pm.start() } }
        } else {
            ContentUnavailableView {
                Label("No project manager", systemImage: "person.crop.circle.badge.questionmark")
            } description: {
                Text("Start the PM on the Mac and it appears here.")
            } actions: {
                Button("Start PM") { pm.start() }
                    .disabled(pm.busy)
            }
        }
    }

    private var threads: some View {
        List {
            if let err = pm.error { Section { Text(err).font(.caption).foregroundStyle(.red) } }
            if let s = pm.summary {
                if !s.workers.isEmpty {
                    Section("Roster") { ForEach(s.workers, id: \.self) { Text($0) } }
                }
                Section("Side questions") {
                    if s.threads.isEmpty {
                        Text("Ask the PM a side question from a thread — they fork off its main line, so the main conversation never hears of them.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(s.threads) { t in
                        Button { openThread = t } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(t.name).font(.body.weight(.medium)).lineLimit(1)
                                    if t.waiting {
                                        Label("waiting", systemImage: "hourglass").font(.caption).foregroundStyle(.orange)
                                    }
                                    if t.forked {
                                        Label("forked", systemImage: "arrow.branch").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(age(t.updated)).font(.caption).foregroundStyle(.secondary)
                                }
                                Text("\(t.turns) turn\(t.turns == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else if pm.error == nil {
                ContentUnavailableView("Loading", systemImage: "hourglass")
            }
        }
        .listStyle(.insetGrouped)
    }

    /// ms since 1970 (the wire's `updated`) as "5m ago".
    private func age(_ ms: Double) -> String {
        CardRow.duration(max(0, Int(Date().timeIntervalSince1970 - ms / 1000)))
    }
}

/// One side thread: its turns (`/manager/thread?key=`), an ask box (`/manager/ask`), and refork.
private struct ThreadView: View {
    let board: BoardStore
    let pm: PMStore          // @Observable — observed as a plain property
    let key: String
    @State private var draft = ""
    @State private var askError: String?

    var body: some View {
        List {
            if let err = pm.error { Section { Text(err).font(.caption).foregroundStyle(.red) } }
            if let t = pm.thread, t.key == key {
                Section {
                    ForEach(t.items ?? []) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.q).font(.body.weight(.medium)).textSelection(.enabled)
                            if let a = item.a {
                                Text(a).textSelection(.enabled)
                            } else if item.failed == true {
                                Text("failed").font(.caption).foregroundStyle(.red)
                            } else {
                                Label("waiting for the PM", systemImage: "hourglass")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    HStack {
                        Text(t.name)
                        Spacer()
                        Button { pm.refork(key) } label: {
                            Label("Refork", systemImage: "arrow.branch")
                        }
                        .font(.caption)
                    }
                }
            }
            Section("Ask") {
                TextField("A side question…", text: $draft, axis: .vertical)
                    .lineLimit(2...5)
                Button("Ask") { Task {
                    let r = await pm.ask(key, draft)
                    if let r, r.error != nil { askError = r.error } else { askError = nil; draft = "" }
                } }
                .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                if let e = askError { Text(e).font(.caption).foregroundStyle(.red) }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Thread")
        .navigationBarTitleDisplayMode(.inline)
        .task { pm.openThread(key) }
        .refreshable { pm.openThread(key) }
    }
}
