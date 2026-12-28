import FleetViewClient
import SwiftUI

/// The board: the recent strip, the running card pinned on top (Settings' option), the cards that
/// need you, the PM, then every project's cards — each project's header has a drag grip to reorder
/// it (like the Mac's) and a chevron to fold it.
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
    /// The project a new terminal is being started in (`/new`), for the header's spinner.
    @State private var creatingProject: String?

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
        // Every project but the PM's, even one with no cards yet — its header's + starts one.
        let projects = snap.projects.filter { $0.id != snap.pm?.projectId }
        let recent = Self.recentCards(snap.terminals)
        List {
            // The Mac's recent strip: every card that has been active, most recent first.
            if !recent.isEmpty {
                Section("Recent") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(recent) { t in
                                Button { selectedId = t.id } label: {
                                    RecentChip(term: t, project: snap.projects.first { $0.id == t.projectId }?.name)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            // The Settings option: the most recently started running card, on top of all of them.
            if fleet.pinRunningCard, let running = Self.latestRunning(snap.terminals) {
                Section("Running now") {
                    row(running, project: snap.projects.first { $0.id == running.projectId }?.name)
                }
            }
            if !needs.isEmpty {
                Section("Needs you") {
                    ForEach(needs) { t in row(t, project: snap.projects.first { $0.id == t.projectId }?.name) }
                }
            }
            if let pm = snap.terminals.first(where: { $0.id == pmId }) {
                Section { row(pm, project: "Project manager") }
            }
            ForEach(projects) { project in
                let folded = board.foldedProjects.contains(project.id)
                Section {
                    if !folded {
                        ForEach(Self.ordered(byProject[project.id] ?? [])) { row($0, project: nil) }
                    }
                } header: {
                    HStack {
                        // The drag grip, like the Mac's: drag it onto another project to reorder.
                        Image(systemName: "line.3.horizontal")
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .frame(width: 18, height: 24)
                            .contentShape(Rectangle())
                            .onDrag {
                                board.draggingProjectId = project.id
                                return NSItemProvider(object: project.id as NSString)
                            }
                            .accessibilityLabel("Reorder \(project.name)")
                        // Fold the project to its header, unfold it again — the web's chevron.
                        Button { board.toggleFold(project.id) } label: {
                            Image(systemName: folded ? "chevron.right" : "chevron.down")
                                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .frame(width: 18)
                        .accessibilityLabel(folded ? "Expand \(project.name)" : "Fold \(project.name)")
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
                        // Start a card in this project from the phone — the web page's plus button.
                        Button { createTerminal(in: project) } label: {
                            if creatingProject == project.id { ProgressView().controlSize(.mini) }
                            else { Image(systemName: "plus").font(.caption.weight(.semibold)) }
                        }
                        .buttonStyle(.plain)
                        .disabled(creatingProject != nil)
                        .accessibilityLabel("New terminal in \(project.name)")
                    }
                    .onDrop(of: [.text], delegate: ProjectReorderDrop(board: board, target: project.id))
                }
                // The whole section is the drop target, not just its header — on the Mac the same:
                // a section is as tall as the cards it holds, and its header the smallest part of it.
                .onDrop(of: [.text], delegate: ProjectReorderDrop(board: board, target: project.id))
            }
            if cards.isEmpty, projects.isEmpty {
                ContentUnavailableView("No cards", systemImage: "rectangle.stack",
                                       description: Text("Cards started on the Mac show up here."))
            }
        }
        .listStyle(.insetGrouped)
    }

    /// `GET /new?projectId=` on the Mac: start a card in this project, then open it.
    private func createTerminal(in project: WebSnapshot.Proj) {
        guard let pid = UUID(uuidString: project.id), creatingProject == nil else { return }
        creatingProject = project.id
        Task {
            defer { creatingProject = nil }
            if let id = await board.newTerminal(projectId: pid) { selectedId = id }
        }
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

    /// The most recently started card that is running — the one pinned on top when the Settings
    /// option is on. `running` is seconds into the current run at snapshot time, so the smallest
    /// is the newest.
    static func latestRunning(_ terms: [WebSnapshot.Term]) -> WebSnapshot.Term? {
        terms.filter { $0.status == "working" && $0.running >= 0 }.min { $0.running < $1.running }
    }

    /// Every card that has been active, most recent first — the Mac's recent strip. A card working
    /// or needing you is active right now (0); otherwise the smallest of its idle/finished clocks.
    static func recentCards(_ terms: [WebSnapshot.Term]) -> [WebSnapshot.Term] {
        terms.filter { Self.lastActive($0) != nil }
            .sorted { a, b in
                let (x, y) = (Self.lastActive(a)!, Self.lastActive(b)!)
                return x == y ? a.id < b.id : x < y
            }
    }

    static func lastActive(_ t: WebSnapshot.Term) -> Int? {
        if t.status == "working" || t.status == "needsYou" { return 0 }
        return [t.idle, t.finished].filter { $0 >= 0 }.min()
    }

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

/// Drag a project's header onto another's to reorder the board (`/project/move` on the Mac, so
/// every client follows). Only our own drags count — the dragged id is set when the drag starts —
/// and the move happens once, on release: reordering live on every hover would oscillate as the
/// two sections swap under the pointer.
struct ProjectReorderDrop: DropDelegate {
    let board: BoardStore
    let target: String

    func validateDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated { board.draggingProjectId != nil }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated {
            defer { board.draggingProjectId = nil }
            guard let dragged = board.draggingProjectId, dragged != target else { return false }
            Task { await board.moveProject(id: dragged, onto: target) }
            return true
        }
    }
}

/// One card in the Recent strip: name, status dot, prompt, project — a compact chip that opens
/// the card, scrolling horizontally like the Mac's strip.
struct RecentChip: View {
    let term: WebSnapshot.Term
    let project: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                StatusDot(status: term.status)
                Text(term.name).font(.subheadline.weight(.medium)).lineLimit(1)
            }
            if !term.prompt.isEmpty {
                Text(term.prompt).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }
            if let project { Text(project).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
        }
        .padding(8)
        .frame(width: 150, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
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
