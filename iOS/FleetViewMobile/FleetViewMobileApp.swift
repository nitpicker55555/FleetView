import FleetViewClient
import SwiftUI

@main
struct FleetViewMobileApp: App {
    @State private var fleet = Fleet()
    @Environment(\.scenePhase) private var phase
    /// A `fleetview://pair` link opened from outside — the system Camera scanning the Mac's QR.
    @State private var incoming: PairingLink?

    var body: some Scene {
        WindowGroup {
            RootView(incoming: $incoming)
                .environment(fleet)
                .onOpenURL { url in incoming = PairingLink(url: url) }
        }
        .onChange(of: phase, initial: true) { _, now in
            switch now {
            case .active: fleet.becameActive()
            case .background: fleet.wentToBackground()
            default: break      // .inactive: the app switcher, a notification pulled down — keep going
            }
        }
    }
}

struct RootView: View {
    @Environment(Fleet.self) private var fleet
    @Binding var incoming: PairingLink?

    var body: some View {
        Group {
            if let board = fleet.current {
                BoardView(board: board)
                    .id(board.machineId)       // a different Mac is a different screen, scroll and all
            } else {
                NavigationStack { PairView(onDone: {}) }
            }
        }
        .sheet(item: Binding(get: { incoming.map(IncomingLink.init) }, set: { incoming = $0?.link })) { item in
            NavigationStack { PairView(link: item.link, onDone: { incoming = nil }) }
        }
    }
}

private struct IncomingLink: Identifiable {
    let link: PairingLink
    var id: String { link.machineId + link.code }
}
