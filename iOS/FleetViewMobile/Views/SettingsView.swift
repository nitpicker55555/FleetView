import FleetViewClient
import SwiftUI

struct SettingsView: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    @State private var pairing = false
    @State private var confirmUnpair: PairedMac?

    var body: some View {
        List {
            Section("Macs") {
                ForEach(fleet.macs.macs) { mac in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(mac.machine.name).font(.body.weight(.medium))
                            if let link = fleet.boards[mac.id]?.link, link == .unpaired {
                                Text("unpaired").font(.caption).foregroundStyle(.red)
                            }
                        }
                        Text(addresses(mac)).font(.caption.monospaced()).foregroundStyle(.secondary)
                        if let board = fleet.boards[mac.id] {
                            Text(streamState(board)).font(.caption).foregroundStyle(.secondary)
                        }
                        Text("Paired \(mac.pairedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .swipeActions {
                        Button("Unpair", role: .destructive) { confirmUnpair = mac }
                    }
                }
                Button { pairing = true } label: { Label("Pair a Mac", systemImage: "plus") }
            }
            Section {
                Toggle("Card attention", isOn: Binding(
                    get: { fleet.notifier.enabled },
                    set: { on in
                        fleet.notifier.enabled = on
                        if on { fleet.notifier.requestAuthorization() }
                    }))
            } header: {
                Text("Notifications")
            } footer: {
                Text("Local notifications when a card needs you, finishes, or exits, and a summary when you come back. Push needs a paid developer account; until then these are local.")
            }
            Section {
                Toggle("Running card on top", isOn: Binding(
                    get: { fleet.pinRunningCard },
                    set: { fleet.pinRunningCard = $0 }))
            } header: {
                Text("Board")
            } footer: {
                Text("Pins the most recently started running card above every other section of the board, so it is the first thing you see.")
            }
            Section {
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")
                LabeledContent("API", value: "\(FleetAPI.version)")
            } footer: {
                Text("Unpairing removes this iPhone's key for that Mac. To stop a lost phone, revoke it on the Mac instead.")
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .sheet(isPresented: $pairing) { NavigationStack { PairView(onDone: { pairing = false }) } }
        .confirmationDialog("Unpair \(confirmUnpair?.machine.name ?? "")?", isPresented: Binding(
            get: { confirmUnpair != nil }, set: { if !$0 { confirmUnpair = nil } }), titleVisibility: .visible) {
            Button("Unpair", role: .destructive) {
                if let m = confirmUnpair { fleet.unpair(m.id) }
                confirmUnpair = nil
            }
        } message: {
            Text("You'll need to scan a new code on the Mac to connect again.")
        }
    }

    private func addresses(_ mac: PairedMac) -> String {
        [mac.machine.lan, mac.machine.host.map { "\($0).local" }, mac.machine.tailscale]
            .compactMap { $0 }.map { "\($0):\(mac.machine.port)" }.joined(separator: " · ")
    }

    private func streamState(_ board: BoardStore) -> String {
        switch board.stream.state {
        case .connected: return "live updates on"
        case .connecting: return "live updates connecting"
        case .reconnecting(let n): return "live updates reconnecting (\(n))"
        case .idle: return "live updates off"
        }
    }
}
