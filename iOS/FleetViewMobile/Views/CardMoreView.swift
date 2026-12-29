import FleetViewClient
import Foundation
import SwiftUI

/// The card's More tab: its facts (what the board already carries), what will make its agent act
/// on its own (`/triggers`, with cancel), what it committed and left uncommitted (`/commits`,
/// `/writers`), the files under its cwd (`/browse`), and a side question to its agent (`/ask`).
///
/// Replaces the phase-4 placeholder, which held only the facts.
struct CardMoreView: View {
    let board: BoardStore
    let termId: String
    @State private var extra: CardExtraStore

    init(board: BoardStore, termId: String) {
        self.board = board
        self.termId = termId
        _extra = State(initialValue: CardExtraStore(board: board, termId: termId))
    }

    private var term: WebSnapshot.Term? { extra.term }

    var body: some View {
        List {
            factsSection
            triggersSection
            commitsSection
            filesSection
            askSection
        }
        .listStyle(.insetGrouped)
        .task { extra.reload() }
        .refreshable { extra.reload() }
    }

    // MARK: - Facts (what the board already carries)

    @ViewBuilder
    private var factsSection: some View {
        if let term {
            Section {
                HStack(spacing: 10) {
                    StatusDot(status: term.status)
                    Text(term.statusLabel.capitalized).font(.headline)
                    Spacer()
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        if let r = board.clock(term.running, now: ctx.date) {
                            Text("running " + CardRow.duration(r)).monospacedDigit().foregroundStyle(.secondary)
                        } else if let f = board.clock(term.finished, now: ctx.date) {
                            Text("finished " + CardRow.duration(f) + " ago").monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if !term.prompt.isEmpty {
                Section("Last prompt") { Text(term.prompt).textSelection(.enabled) }
            }
            Section {
                LabeledContent("Agent", value: term.agent.isEmpty ? "shell" : term.agent)
                LabeledContent("Tokens", value: CardRow.tokens(term.tokens))
                if term.lastRun >= 0 {
                    LabeledContent("Last run", value: CardRow.duration(term.lastRun))
                }
                LabeledContent("Window", value: term.window)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Folder").font(.caption).foregroundStyle(.secondary)
                    Text(term.cwd).font(.footnote.monospaced()).textSelection(.enabled)
                }
                if let trig = term.trig {
                    LabeledContent("Triggers", value: "\(trig)" + (term.trigTimed.map { " (\($0) timed)" } ?? ""))
                }
            }
        } else {
            Section {
                ContentUnavailableView("This card is gone", systemImage: "rectangle.slash",
                                       description: Text("It was removed on the Mac."))
            }
        }
    }

    // MARK: - Triggers (/triggers)

    @ViewBuilder
    private var triggersSection: some View {
        Section {
            if let err = extra.triggersError { Text(err).font(.caption).foregroundStyle(.red) }
            if let t = extra.triggers {
                if t.items.isEmpty {
                    Text(t.reported < 0
                         ? "The agent has not reported its schedules yet."
                         : "Nothing will make this agent act on its own.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(t.items) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Label(item.kind, systemImage: icon(item.kind)).font(.caption).foregroundStyle(.secondary)
                            if item.wakeup { Text("wakeup").font(.caption2).foregroundStyle(.purple) }
                            if item.cancelling { Text("cancelling").font(.caption2).foregroundStyle(.red) }
                            Spacer()
                            if item.next >= 0 {
                                Text("next in " + CardRow.duration(item.next))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Text(item.text).font(.subheadline).lineLimit(3).textSelection(.enabled)
                    }
                    .swipeActions {
                        Button("Cancel", role: .destructive) { extra.cancelTrigger(item) }
                    }
                }
            }
        } header: {
            HStack {
                Text("Triggers")
                if let t = extra.triggers, t.agentRunning {
                    Spacer()
                    Text(t.agent).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func icon(_ kind: String) -> String {
        switch kind {
        case "cron": return "clock"
        case "background": return "play.rectangle"
        case "launchd": return "gearshape"
        default: return "bolt"
        }
    }

    // MARK: - Commits and uncommitted files (/commits, /writers)

    @ViewBuilder
    private var commitsSection: some View {
        Section {
            if let err = extra.commitsError { Text(err).font(.caption).foregroundStyle(.red) }
            if let c = extra.commits {
                if c.commits.isEmpty && c.uncommitted.isEmpty {
                    Text("No commits and no uncommitted files attributed to this card.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(c.commits) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.subject).font(.subheadline).lineLimit(2).textSelection(.enabled)
                        HStack(spacing: 8) {
                            Text(row.sha.prefix(8)).font(.caption2.monospaced()).foregroundStyle(.secondary)
                            Text(row.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            Spacer()
                            Text(age(row.committed)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                ForEach(c.uncommitted) { repo in
                    Section {
                        ForEach(repo.files, id: \.self) { f in
                            Label(f, systemImage: repo.untracked.contains(f) ? "doc.badge.plus" : "doc")
                                .font(.footnote.monospaced())
                        }
                    } header: {
                        Text((repo.repo as NSString).lastPathComponent + " — uncommitted")
                            .font(.caption)
                    }
                }
                if let w = extra.writers, !w.files.isEmpty {
                    Section("Who wrote what (\(term?.cwd ?? "") last)") {
                        ForEach(w.files) { f in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.path).font(.footnote.monospaced()).lineLimit(1)
                                let who = f.writers.compactMap { w in w.name ?? (w.transcript as NSString).lastPathComponent }
                                if !who.isEmpty {
                                    Text(who.joined(separator: ", ")).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
        } header: { Text("Commits") }
    }

    // MARK: - Files under the card's cwd (/browse)

    @ViewBuilder
    private var filesSection: some View {
        Section("Files in its folder") {
            if let l = extra.files {
                ForEach(l.entries.prefix(30)) { e in
                    Label(e.name, systemImage: e.dir ? "folder" : "doc")
                        .font(.footnote)
                }
                if l.entries.count > 30 {
                    Text("… \(l.entries.count - 30) more — browse the folder in the Files tab.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if let cwd = term?.cwd, !cwd.isEmpty {
                Text(cwd).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    // MARK: - Side question (/ask)

    private var askSection: some View {
        Section("Ask the agent") {
            AskBox(extra: extra)
        }
    }

    private func age(_ s: Int) -> String {
        CardRow.duration(max(0, Int(Date().timeIntervalSince1970) - s)) + " ago"
    }
}

/// `/ask?id=&q=` — the answer takes as long as the agent takes (10-30 s), so it shows inline.
private struct AskBox: View {
    let extra: CardExtraStore   // @Observable — observed as a plain property
    @State private var draft = ""

    var body: some View {
        TextField("A side question (forked off its session)…", text: $draft, axis: .vertical)
            .lineLimit(2...4)
        Button {
            let q = draft
            draft = ""
            extra.ask(q)
        } label: {
            HStack {
                if extra.askBusy { ProgressView().controlSize(.small) }
                Text("Ask")
            }
        }
        .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || extra.askBusy)
        if let a = extra.askAnswer {
            Text(a).font(.footnote).textSelection(.enabled)
        }
    }
}
