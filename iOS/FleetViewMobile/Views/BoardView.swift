import FleetViewClient
import SwiftUI

/// The board: the cards that need you first, the PM, then every project's cards.
struct BoardView: View {
    @Environment(Fleet.self) private var fleet
    let board: BoardStore
    @State private var pairing = false
    @State private var selectedId: String?
    /// The ⚡ list (fleet triggers) — the web's main-dashboard header button.
    @State private var fleetTriggers = false
    /// A project's archive drawer (removed cards, restorable).
    @State private var archiveProject: WebSnapshot.Proj?
    /// Card row swipe: remove archives server-side (`/action?do=remove`).
    @State private var confirmArchive: WebSnapshot.Term?

    var body: some View {
        NavigationStack {
            Group {
                if let snap = board.snapshot {
                    list(snap)
                } else {
                    waiting
                }
            }
            .navigationTitle(board.mac.machine.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { macMenu }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { fleetTriggers = true } label: {
                        let running = board.snapshot?.fleetTriggersRunning ?? 0
                        Image(systemName: "bolt")
                            .badge(running > 0 ? "\(running)" : nil)
                    }
                    .accessibilityLabel("Fleet triggers")
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                ConnectionPill(board: board).padding(.vertical, 6)
            }
            .refreshable { board.reconnect() }
            // A notification tap (fleetview://card) lands here: open that card's sheet.
            .onChange(of: fleet.openCard, initial: true) { _, req in
                guard let req, req.machineId == board.machineId else { return }
                _ = fleet.consumeOpenCard()
                selectedId = req.cardId
            }
            .sheet(item: Binding(get: { selectedId.map(CardSheet.init) }, set: { selectedId = $0?.id })) { sheet in
                NavigationStack { CardDetailView(board: board, termId: sheet.id) }
                    .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $pairing) { NavigationStack { PairView(onDone: { pairing = false }) } }
            .sheet(isPresented: $fleetTriggers) {
                FleetTriggersView(board: board)
            }
            .sheet(item: $archiveProject) { project in
                ArchiveView(board: board, project: project)
            }
            .confirmationDialog("Archive \(confirmArchive?.name ?? "")?", isPresented: Binding(
                get: { confirmArchive != nil }, set: { if !$0 { confirmArchive = nil } }), titleVisibility: .visible) {
                Button("Archive", role: .destructive) {
                    if let t = confirmArchive, let id = UUID(uuidString: t.id) {
                        Task {
                            _ = try? await board.api()?.action(id: id, do: "remove")
                            board.refetchState()
                        }
                    }
                    confirmArchive = nil
                }
            } message: {
                Text("The card leaves the board and lands in the project's history, restorable from there.")
            }
        }
    }

    private var waiting: some View {
        ContentUnavailableView {
            Label("Connecting to \(board.mac.machine.name)", systemImage: "antenna.radiowaves.left.and.right")
        } description: {
            Text(board.lastError == nil ? "Looking for it on the Wi-Fi and on Tailscale." : "Still trying. Pull down to try again now.")
        }
    }

    private var macMenu: some View {
        Menu {
            ForEach(fleet.macs.macs) { mac in
                Button {
                    fleet.macs.selectedId = mac.id
                } label: {
                    if mac.id == board.machineId { Label(mac.machine.name, systemImage: "checkmark") }
                    else { Text(mac.machine.name) }
                }
            }
            Divider()
            Button { pairing = true } label: { Label("Pair another Mac", systemImage: "plus") }
        } label: {
            Image(systemName: "desktopcomputer")
        }
    }

    @ViewBuilder
    private func list(_ snap: WebSnapshot) -> some View {
        let pmId = snap.pm?.id
        let cards = snap.terminals.filter { $0.id != pmId }
        let needs = cards.filter { $0.status == "needsYou" }
        let byProject = Dictionary(grouping: cards, by: \.projectId)
        List {
            if !needs.isEmpty {
                Section("Needs you") {
                    ForEach(needs) { t in row(t, project: snap.projects.first { $0.id == t.projectId }?.name) }
                }
            }
            if let pm = snap.terminals.first(where: { $0.id == pmId }) {
                Section { row(pm, project: "Project manager") }
            }
            ForEach(snap.projects.filter { p in byProject[p.id] != nil && p.id != snap.pm?.projectId }) { project in
                Section {
                    ForEach(Self.ordered(byProject[project.id] ?? [])) { row($0, project: nil) }
                } header: {
                    HStack {
                        Text(project.name)
                        Spacer()
                        let running = (byProject[project.id] ?? []).filter { $0.status == "working" }.count
                        if running > 0 { Text("\(running) running").foregroundStyle(.blue) }
                        // The project's history (removed cards): shown when there is any.
                        if let h = project.history, h > 0 {
                            Button { archiveProject = project } label: {
                                Label("\(h)", systemImage: "archivebox").font(.caption)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            if cards.isEmpty {
                ContentUnavailableView("No cards", systemImage: "rectangle.stack",
                                       description: Text("Cards started on the Mac show up here."))
            }
        }
        .listStyle(.insetGrouped)
    }

    private func row(_ t: WebSnapshot.Term, project: String?) -> some View {
        Button { selectedId = t.id } label: { CardRow(board: board, term: t, project: project) }
            .buttonStyle(.plain)
            .swipeActions {
                // Removing a card archives it server-side (it stays in the project's history).
                Button("Archive", role: .destructive) { confirmArchive = t }
            }
    }

    private struct CardSheet: Identifiable { let id: String }

    /// Live cards before dead ones; otherwise the Mac's order, which is the board's.
    static func ordered(_ cards: [WebSnapshot.Term]) -> [WebSnapshot.Term] {
        func rank(_ s: String) -> Int {
            switch s {
            case "needsYou": return 0
            case "working": return 1
            case "idle", "shell": return 2
            default: return 3
            }
        }
        return cards.enumerated().sorted { a, b in
            let ra = rank(a.element.status), rb = rank(b.element.status)
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }
}

struct CardRow: View {
    let board: BoardStore
    let term: WebSnapshot.Term
    let project: String?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            StatusDot(status: term.status)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(term.name).font(.body.weight(.medium)).lineLimit(1)
                    if term.done { Image(systemName: "checkmark.seal.fill").foregroundStyle(.green).font(.caption) }
                    if term.pmw == true { Image(systemName: "person.badge.shield.checkmark").foregroundStyle(.secondary).font(.caption) }
                    Spacer(minLength: 4)
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(clockText(ctx.date)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                if !term.prompt.isEmpty {
                    Text(term.prompt).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
                HStack(spacing: 8) {
                    Text(term.statusLabel).foregroundStyle(StatusDot.color(term.status))
                    if !term.agent.isEmpty { Text(term.agent) }
                    if term.tokens > 0 { Text(Self.tokens(term.tokens)) }
                    if let project { Text(project).lineLimit(1) }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private func clockText(_ now: Date) -> String {
        if let r = board.clock(term.running, now: now) { return Self.duration(r) }
        if let f = board.clock(term.finished, now: now) { return Self.duration(f) + " ago" }
        if let i = board.clock(term.idle, now: now), term.status != "closed" { return Self.duration(i) + " ago" }
        return ""
    }

    static func duration(_ s: Int) -> String {
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" + (s < 600 ? " \(s % 60)s" : "") }
        if s < 86400 { return "\(s / 3600)h \(s % 3600 / 60)m" }
        return "\(s / 86400)d"
    }

    static func tokens(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1_000_000)
            : n >= 1000 ? String(format: "%.1fk", Double(n) / 1000) : "\(n)"
    }
}

struct StatusDot: View {
    let status: String
    var body: some View {
        Circle().fill(Self.color(status)).frame(width: 10, height: 10)
            .overlay {
                if status == "working" {
                    Circle().stroke(Self.color(status).opacity(0.4), lineWidth: 4).frame(width: 16, height: 16)
                }
            }
    }

    static func color(_ status: String) -> Color {
        switch status {
        case "working": return .blue
        case "needsYou": return .orange
        case "idle": return .green
        case "shell": return .teal
        default: return .gray        // closed, exited
        }
    }
}

/// How the phone reaches the Mac right now — and, when it does not, how old the board is.
struct ConnectionPill: View {
    let board: BoardStore

    var body: some View {
        TimelineView(.periodic(from: .now, by: 10)) { ctx in
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.caption2.weight(.bold))
                Text(text(ctx.date)).font(.caption.weight(.medium))
            }
            .foregroundStyle(color)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(color.opacity(0.12), in: Capsule())
            .animation(.default, value: board.link)
        }
    }

    private var symbol: String {
        switch board.link {
        case .connected(.lan, _): return "wifi"
        case .connected: return "network"
        case .connecting: return "arrow.triangle.2.circlepath"
        case .offline: return "wifi.slash"
        case .unpaired: return "lock.slash"
        case .stopped: return "pause"
        }
    }

    private var color: Color {
        switch board.link {
        case .connected(_, true): return .green
        case .connected(_, false): return .yellow
        case .connecting, .stopped: return .secondary
        case .offline, .unpaired: return .red
        }
    }

    private func text(_ now: Date) -> String {
        switch board.link {
        case .connected(let kind, let verified):
            let via = kind == .lan ? "Wi-Fi" : kind == .tailscale ? "Tailscale" : "Relay"
            var s = verified ? "Connected · \(via)" : "Connected · \(via) · update FleetView on the Mac"
            // The long poll keeps the board coming even while the doorbell socket reconnects.
            if case .reconnecting = board.stream.state { s += " · live updates reconnecting" }
            return s
        case .connecting:
            return board.fromCache ? "Connecting · showing \(age(now))" : "Connecting…"
        case .offline:
            return board.snapshot == nil ? "Can't reach the Mac" : "Offline · board from \(age(now))"
        case .unpaired:
            return "This iPhone was unpaired on the Mac — pair again in Settings"
        case .stopped:
            return "Paused"
        }
    }

    private func age(_ now: Date) -> String {
        guard let at = board.receivedAt else { return "earlier" }
        let s = Int(now.timeIntervalSince(at))
        return s < 60 ? "just now" : CardRow.duration(s) + " ago"
    }
}
