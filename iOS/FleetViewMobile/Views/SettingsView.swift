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
}
