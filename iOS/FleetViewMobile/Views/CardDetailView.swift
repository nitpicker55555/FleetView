import FleetViewClient
import SwiftUI

/// One card, read-only for now: what it is doing and where. Chat, composer and terminal arrive in
/// phases 3 and 4 (docs/design/2026-12-25-ios-client.md); until then this is the board's detail.
struct CardDetailView: View {
    let board: BoardStore
    let termId: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // Looked up on every update, so the sheet follows the card while it is open.
        let term = board.snapshot?.terminals.first { $0.id == termId }
        List {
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
                    if term.status == "needsYou" {
                        Label("Waiting for an answer. Answering from the phone comes with the chat view.",
                              systemImage: "hand.raised").foregroundStyle(.orange).font(.callout)
                    }
                }
                if !term.prompt.isEmpty {
                    Section("Last prompt") { Text(term.prompt).textSelection(.enabled) }
                }
                if let cut = term.cut {
                    Section("Cut off by Esc") { Text(cut).textSelection(.enabled).foregroundStyle(.secondary) }
                }
                Section {
                    LabeledContent("Agent", value: term.agent.isEmpty ? "shell" : term.agent)
                    LabeledContent("Tokens", value: CardRow.tokens(term.tokens))
                    if let last = term.lastRun >= 0 ? term.lastRun : nil {
                        LabeledContent("Last run", value: CardRow.duration(last))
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
                ContentUnavailableView("This card is gone", systemImage: "rectangle.slash",
                                       description: Text("It was removed on the Mac."))
            }
        }
        .navigationTitle(term?.name ?? "Card")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
}
