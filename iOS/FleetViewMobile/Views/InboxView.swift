import FleetViewClient
import SwiftUI

/// The attention list: every card that needs you, finished since you last looked, or exited — from
/// the board's live statuses plus the `attn` doorbell events the Notifier recorded. A notification
/// tap opens the card here (through the board's deep link).
struct InboxView: View {
    @Environment(Fleet.self) private var fleet
    let board: BoardStore
    @State private var selected: WebSnapshot.Term?

    var body: some View {
        NavigationStack {
            List {
                let snap = board.snapshot
                let needs = snap?.terminals.filter { $0.status == "needsYou" } ?? []
                if !needs.isEmpty {
                    Section("Needs you") {
                        ForEach(needs) { t in
                            Button { selected = t } label: { row(t, badge: "needs you", color: .orange) }
                                .buttonStyle(.plain)
                        }
                    }
                }
                let entries = fleet.notifier.entries(for: board.machineId)
                if !entries.isEmpty {
                    Section("Attention") {
                        ForEach(entries) { e in
                            Button { openEntry(e) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        if !e.seen {
                                            Circle().fill(.blue).frame(width: 7, height: 7)
                                        }
                                        Text(e.name).font(.body.weight(.medium)).lineLimit(1)
                                        Spacer()
                                        Text(e.at.formatted(date: .omitted, time: .shortened))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    HStack(spacing: 6) {
                                        Label(label(e.attn), systemImage: icon(e.attn))
                                            .font(.caption).foregroundStyle(color(e.attn))
                                        if !e.prompt.isEmpty {
                                            Text(e.prompt).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                        }
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if needs.isEmpty && entries.isEmpty {
                    ContentUnavailableView("Nothing needs you", systemImage: "checkmark.circle",
                                           description: Text("Cards that need an answer, finish, or exit land here."))
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Inbox")
            .sheet(item: $selected) { term in
                NavigationStack { CardDetailView(board: board, termId: term.id) }
                    .presentationDetents([.large])
            }
            .onAppear { fleet.notifier.markSeen(board.machineId) }
        }
    }

    private func openEntry(_ e: Notifier.Entry) {
        // Open here when the card is still on the board; otherwise hand it to the board's deep link.
        if let t = board.snapshot?.terminals.first(where: { $0.id == e.cardId }) { selected = t }
        else { fleet.openCardLink(machineId: board.machineId, cardId: e.cardId) }
    }

    private func row(_ t: WebSnapshot.Term, badge: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                StatusDot(status: t.status)
                Text(t.name).font(.body.weight(.medium)).lineLimit(1)
            }
            HStack(spacing: 6) {
                Text(badge).font(.caption).foregroundStyle(color)
                if !t.prompt.isEmpty { Text(t.prompt).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            }
        }
    }

    private func label(_ a: StreamEvent.Attention) -> String {
        switch a {
        case .needsYou: return "needs you"
        case .finished: return "finished"
        case .exited: return "exited"
        }
    }

    private func icon(_ a: StreamEvent.Attention) -> String {
        switch a {
        case .needsYou: return "hand.raised.fill"
        case .finished: return "checkmark.circle"
        case .exited: return "xmark.octagon"
        }
    }

    private func color(_ a: StreamEvent.Attention) -> Color {
        switch a {
        case .needsYou: return .orange
        case .finished: return .green
        case .exited: return .red
        }
    }
}
