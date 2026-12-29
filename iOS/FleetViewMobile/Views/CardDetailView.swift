import FleetViewClient
import SwiftUI

/// One card: segmented **Chat | Terminal | More**.
///
/// - Chat is the native transcript with the composer (phase 3).
/// - Terminal is the card's `/term` PTY stream in SwiftTerm, with Take over (phase 4).
/// - More is the card's extras: triggers, commits, its files, side questions (phase 5), on top of
///   the facts the board already carries.
struct CardDetailView: View {
    let board: BoardStore
    let termId: String
    @Environment(\.dismiss) private var dismiss
    @State private var tab: Tab = .chat

    private enum Tab: String, CaseIterable {
        case chat = "Chat", terminal = "Terminal", more = "More"
    }

    private var term: WebSnapshot.Term? {
        // Looked up on every update, so the sheet follows the card while it is open.
        board.snapshot?.terminals.first { $0.id == termId }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal).padding(.vertical, 6)
            switch tab {
            case .chat:
                ChatView(board: board, termId: termId)
            case .terminal:
                if let term, term.canOpen {
                    CardTerminalView(board: board, termId: termId)
                } else {
                    ContentUnavailableView("No live session", systemImage: "terminal",
                                           description: Text("This card has no terminal to attach to right now."))
                }
            case .more:
                CardMoreView(board: board, termId: termId)
            }
        }
        .navigationTitle(term?.name ?? "Card")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
}
