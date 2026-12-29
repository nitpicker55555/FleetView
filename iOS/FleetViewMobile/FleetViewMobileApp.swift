import FleetViewClient
import SwiftUI

@main
struct FleetViewMobileApp: App {
    @State private var fleet = Fleet()
    @Environment(\.scenePhase) private var phase
    /// A `fleetview://pair` link opened from outside — the system Camera scanning the Mac's QR.
    @State private var incoming: PairingLink?
    @State private var tab: RootTab = .board

    enum RootTab { case board, inbox, pm, files, settings }

    var body: some Scene {
        WindowGroup {
            RootView(incoming: $incoming, tab: $tab)
                .environment(fleet)
                .onOpenURL { url in
                    if let link = PairingLink(url: url) {
                        incoming = link
                    } else if url.scheme?.lowercased() == "fleetview", url.host?.lowercased() == "card",
                              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                              let m = items.first(where: { $0.name == "m" })?.value,
                              let id = items.first(where: { $0.name == "id" })?.value {
                        // A notification tap: show the board and open the card it was about.
                        tab = .board
                        fleet.openCardLink(machineId: m, cardId: id)
                    }
                }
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
    @Binding var tab: FleetViewMobileApp.RootTab

    var body: some View {
        Group {
            if let board = fleet.current {
                TabView(selection: $tab) {
                    BoardView(board: board)
                        .tag(FleetViewMobileApp.RootTab.board)
                        .tabItem { Label("Board", systemImage: "square.grid.2x2") }
                    InboxView(board: board)
                        .tag(FleetViewMobileApp.RootTab.inbox)
                        .tabItem { Label("Inbox", systemImage: "tray") }
                        .badge(fleet.notifier.unseenCount(for: board.machineId) > 0
                               ? "\(fleet.notifier.unseenCount(for: board.machineId))" : nil)
                    PMView(board: board)
                        .tag(FleetViewMobileApp.RootTab.pm)
                        .tabItem { Label("PM", systemImage: "person.badge.shield.checkmark") }
                        .badge(PMStore.unseenCount(board) > 0 ? "\(PMStore.unseenCount(board))" : nil)
                    FilesView(board: board)
                        .tag(FleetViewMobileApp.RootTab.files)
                        .tabItem { Label("Files", systemImage: "folder") }
                        .badge(FilesStore.unseen(board) ? "•" : nil)
                    NavigationStack { SettingsView() }
                        .tag(FleetViewMobileApp.RootTab.settings)
                        .tabItem { Label("Settings", systemImage: "gearshape") }
                }
                .id(board.machineId)   // a different Mac is a different screen, tabs and all
            } else {
                NavigationStack { PairView(onDone: {}) }
            }
        }
        .task { fleet.notifier.requestAuthorization() }
        .sheet(item: Binding(get: { incoming.map(IncomingLink.init) }, set: { incoming = $0?.link })) { item in
            NavigationStack { PairView(link: item.link, onDone: { incoming = nil }) }
        }
    }
}

private struct IncomingLink: Identifiable {
    let link: PairingLink
    var id: String { link.machineId + link.code }
}
