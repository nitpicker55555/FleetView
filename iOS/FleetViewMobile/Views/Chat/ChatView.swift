import FleetViewClient
import SwiftUI

/// A card's chat: the transcript as a native list that grows at the bottom and pages older messages
/// in on scroll-up (`before=`), the sends in flight with their `wait=1` outcome, and the composer.
/// Doorbell `conv` events and the long poll both land in `ChatStore` — whichever arrives first.
struct ChatView: View {
    let board: BoardStore
    let termId: String
    @State private var chat: ChatStore
    @State private var scrollId: String? = "bottom"
    @State private var nearBottom = true
    @State private var visibleRect = CGRect.zero
    @State private var contentSize = CGSize.zero

    init(board: BoardStore, termId: String) {
        self.board = board
        self.termId = termId
        _chat = State(initialValue: board.chat(for: termId))
    }

    private var lastKey: String? {
        chat.messages.last.map { "\($0.rowId)\(chat.outgoing.count)" }
    }

    var body: some View {
        VStack(spacing: 0) {
            infoHeader
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if chat.shell {
                        // A plain shell has no conversation: its scrollback (`/capture`), as the
                        // web page's shellview shows it.
                        if let sb = chat.scrollback, !sb.isEmpty {
                            Text(sb)
                                .font(.footnote.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            Text("Nothing on screen yet.").font(.caption2).foregroundStyle(.secondary)
                        }
                    } else {
                        topSentinel
                        ForEach(Array(chat.messages.enumerated()), id: \.offset) { _, m in
                            MessageRow(chat: chat, msg: m)
                        }
                        ForEach(chat.outgoing) { o in
                            OutgoingRow(chat: chat, o: o)
                        }
                    }
                    bottomSentinel
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
            .scrollPosition(id: $scrollId, anchor: .bottom)
            .onScrollGeometryChange(for: CGRect.self, of: \.visibleRect) { _, r in visibleRect = r }
            .onScrollGeometryChange(for: CGSize.self, of: \.contentSize) { _, s in contentSize = s }
            .onChange(of: lastKey) {
                nearBottom = contentSize.height - visibleRect.maxY < 140
                if nearBottom { scrollId = "bottom" }
            }
            if let err = chat.loadError, chat.messages.isEmpty {
                Text(err).font(.caption).foregroundStyle(.red).padding(.horizontal)
            }
            Composer(chat: chat, board: board)
        }
        .task {
            chat.open()
            chat.loadPrompts()
        }
        .onDisappear { chat.close() }
    }

    /// Model, permission mode, context fill, live status — the web's #sinfo strip.
    private var infoHeader: some View {
        HStack(spacing: 8) {
            if let status = chat.info?.status, !status.isEmpty {
                Label(status, systemImage: "circle.fill")
                    .font(.caption2)
                    .foregroundStyle(StatusDot.color(status))
                    .lineLimit(1)
            }
            if let model = chat.info?.model {
                Text(model.replacingOccurrences(of: "claude-", with: ""))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let pm = chat.info?.permissionMode, pm != "default" {
                Text(pm).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            if let info = chat.info, info.contextWindow > 0, info.contextTokens > 0 {
                let pct = min(100, info.contextTokens * 100 / info.contextWindow)
                HStack(spacing: 4) {
                    GeometryReader { geo in
                        Rectangle().fill(pct >= 90 ? .red : .secondary)
                            .frame(width: geo.size.width * CGFloat(pct) / 100)
                    }
                    .frame(width: 40, height: 4)
                    Text("\(pct)%").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal).padding(.vertical, 4)
        .background(.bar)
    }

    private var topSentinel: some View {
        VStack {
            if chat.loadingOlder {
                ProgressView().controlSize(.small)
            } else if chat.more {
                Button("Load older") { chat.loadOlder() }
                    .font(.caption).foregroundStyle(.tint)
            } else if !chat.messages.isEmpty {
                Text("— start of the conversation —").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .onAppear { if chat.more, !chat.loadingOlder { chat.loadOlder() } }
    }

    private var bottomSentinel: some View {
        Color.clear.frame(height: 1).id("bottom")
    }
}

/// A send on its way, with how far it has got: a ring while sending (amber on retry), one check
/// once the Mac has typed it and seen it submitted, a warning with "press Enter" when it is stuck,
/// a cross with retry when it failed.
struct OutgoingRow: View {
    let chat: ChatStore
    let o: ChatStore.Outgoing

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(o.text).font(.body).textSelection(.enabled)
                    .padding(10)
                    .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
                HStack(spacing: 4) {
                    switch o.state {
                    case .sending, .retry:
                        ProgressView().controlSize(.mini)
                        Text(o.state == .retry ? "retrying \(o.tries)" : "sending").font(.caption2).foregroundStyle(.secondary)
                    case .sent:
                        Image(systemName: "checkmark").font(.caption2).foregroundStyle(.green)
                    case .stuck:
                        Button { chat.pressEnter(o) } label: {
                            Label("stuck — press Enter", systemImage: "exclamationmark.triangle")
                                .font(.caption2).foregroundStyle(.orange)
                        }
                    case .failed:
                        Button { chat.retry(o) } label: {
                            Label("not sent — retry", systemImage: "xmark")
                                .font(.caption2).foregroundStyle(.red)
                        }
                    }
                }
            }
        }
    }
}
