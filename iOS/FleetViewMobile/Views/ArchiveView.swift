import FleetViewClient
import SwiftUI

/// A project's archive: its removed cards (`/archive?projectId=`), each with a Restore that puts
/// it back on the board with its conversation resumed (`/archive/restore?id=`). The desktop's 🗃
/// drawer; the board's project header opens this when the project has history (`/state`'s
/// `history` count).
struct ArchiveView: View {
    let board: BoardStore
    let project: WebSnapshot.Proj
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [ArchiveRow] = []
    @State private var error: String?
    @State private var restored: RestoreReply?

    var body: some View {
        NavigationStack {
            List {
                if let err = error { Section { Text(err).font(.caption).foregroundStyle(.red) } }
                if rows.isEmpty && error == nil {
                    ContentUnavailableView("Nothing archived", systemImage: "archivebox",
                                           description: Text("Cards removed from this project land here."))
                }
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(row.name).font(.body.weight(.medium)).lineLimit(1)
                            if !row.agent.isEmpty { Text(row.agent).font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            Text("removed " + CardRow.duration(row.removed) + " ago")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if !row.prompt.isEmpty {
                            Text(row.prompt).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        HStack(spacing: 8) {
                            Text(row.cwd).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                            if row.tokens > 0 { Text(CardRow.tokens(row.tokens)).font(.caption2).foregroundStyle(.secondary) }
                        }
                    }
                    .swipeActions {
                        Button("Restore") { Task { await restore(row) } }
                            .tint(.green)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("\(project.name) — history")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") } }
            }
            .task { await load() }
            .refreshable { await load() }
            .alert("Restored", isPresented: Binding(get: { restored?.ok == true }, set: { if !$0 { restored = nil } })) {
                Button("OK") { restored = nil }
            } message: {
                Text(restored?.name.map { "\($0) is back on the board." } ?? "")
            }
        }
    }

    private func load() async {
        guard let api = board.api(), let pid = UUID(uuidString: project.id) else { return }
        do {
            rows = try await api.archive(projectId: pid)
            error = nil
        } catch let e {
            error = String(describing: e)
        }
    }

    private func restore(_ row: ArchiveRow) async {
        guard let api = board.api(), let id = UUID(uuidString: row.id) else { return }
        restored = try? await api.archiveRestore(id: id)
        if restored?.ok == true {
            board.refetchState()       // the card is back on the board
            await load()
        }
    }
}
