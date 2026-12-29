import FleetViewClient
import Foundation
import SwiftUI

/// The ⚡ list: the triggers FleetView itself runs (`/fleet-triggers`), with fire / pause / remove /
/// restore-source-card / log. On the web this is the main dashboard's header button (`#ftrigbtn`,
/// hidden in the PM dock mode), so in the app it hangs off the Board's toolbar.
///
/// The toolbar badge is `/state`'s `fleetTriggersRunning`.
struct FleetTriggersView: View {
    let board: BoardStore
    @Environment(\.dismiss) private var dismiss
    @State private var triggers: [FleetTriggerEntry] = []
    @State private var error: String?
    @State private var log: (id: String, text: String)?

    var body: some View {
        NavigationStack {
            List {
                if let err = error { Section { Text(err).font(.caption).foregroundStyle(.red) } }
                if triggers.isEmpty && error == nil {
                    ContentUnavailableView("No fleet triggers", systemImage: "bolt.slash",
                        description: Text("Triggers FleetView runs itself — created by an agent's card, they outlive it."))
                }
                ForEach(triggers) { e in
                    row(e)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Fleet triggers")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") } }
            }
            .task { await load() }
            .refreshable { await load() }
            .sheet(item: Binding(get: { log.map(LogItem.init) }, set: { log = $0.map { ($0.id, $0.text) } })) { item in
                NavigationStack {
                    ScrollView {
                        Text(item.text).font(.caption.monospaced()).textSelection(.enabled)
                            .padding()
                    }
                    .navigationTitle("Log")
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { log = nil } } }
                }
            }
        }
    }

    private struct LogItem: Identifiable {
        let id: String; let text: String
        var identity: String { id }
    }

    private func load() async {
        guard let api = board.api() else { return }
        do {
            triggers = try await api.fleetTriggers().triggers
            error = nil
        } catch let e {
            error = String(describing: e)
        }
    }

    private func row(_ e: FleetTriggerEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: e.running ? "bolt.fill" : "bolt")
                    .foregroundStyle(e.running ? .yellow : .secondary)
                Text(e.name).font(.body.weight(.medium)).lineLimit(1)
                if e.paused == true { Text("paused").font(.caption2).foregroundStyle(.orange) }
                Spacer()
                Text(whenText(e.when)).font(.caption).foregroundStyle(.secondary)
            }
            Text(e.run).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
            if let sc = e.sourceCard {
                Text("from: " + sourceText(sc)).font(.caption2).foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Button { Task { _ = try? await board.api()?.fleetTriggerFire(id: e.id); await load() } } label: {
                    Label("Fire", systemImage: "play")
                }
                Button { Task {
                    _ = try? await board.api()?.fleetTriggerPause(id: e.id, on: e.paused != true)
                    await load()
                } } label: {
                    Label(e.paused == true ? "Resume" : "Pause", systemImage: e.paused == true ? "play" : "pause")
                }
                Button { Task {
                    guard let api = board.api(), let l = try? await api.fleetTriggerLog(id: e.id, lines: 200) else { return }
                    log = (e.id, l.log)
                } } label: { Label("Log", systemImage: "doc.plaintext") }
                if e.sourceCard != nil {
                    Button { Task {
                        // Bring the card this trigger came from back onto the board.
                        _ = try? await board.api()?.fleetTriggerRestore(id: e.id)
                        board.refetchState()
                    } } label: { Label("Restore card", systemImage: "arrow.uturn.backward") }
                }
                Button(role: .destructive) { Task {
                    _ = try? await board.api()?.fleetTriggerRm(id: e.id)
                    await load()
                } } label: { Label("Remove", systemImage: "trash") }
            }
            .font(.caption)
        }
        .padding(.vertical, 2)
    }

    private func sourceText(_ sc: SourceCard) -> String {
        switch sc.state {
        case "board": return "a card on the board (\(sc.status ?? ""))"
        case "removed": return sc.name ?? "a removed card"
        default: return "a card that is gone"
        }
    }

    private func whenText(_ w: FleetTriggerWhen) -> String {
        switch w.kind {
        case "cron": return w.cron ?? "cron"
        case "every": return w.every.map { "every " + CardRow.duration(Int($0)) } ?? "every"
        case "at": return w.at.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "once"
        case "watch": return "watch " + (((w.path ?? "") as NSString).lastPathComponent)
        case "check": return "check every " + (w.interval.map { CardRow.duration(Int($0)) } ?? "?")
        default: return "manual"
        }
    }
}
