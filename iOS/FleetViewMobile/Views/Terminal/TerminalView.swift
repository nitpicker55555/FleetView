import FleetViewClient
import SwiftTerm
import SwiftUI

/// The Terminal tab: a SwiftTerm view fed by the card's `/term` WebSocket (raw PTY bytes). Attach
/// runs `tmux attach -f ignore-size`, so the phone watches the desktop-sized screen without
/// resizing it; "Take over" re-attaches without the flag so the phone sets the size. Pinch changes
/// the font (persisted); the size is sent to the Mac only while this tab is in front and taken
/// over. Selection and copy come from SwiftTerm itself plus the key bar's copy button.
struct CardTerminalView: View {
    let board: BoardStore
    let termId: String
    @State private var model: TermSessionModel
    @State private var fontSize: CGFloat

    init(board: BoardStore, termId: String) {
        self.board = board
        self.termId = termId
        _model = State(initialValue: TermSessionModel(board: board, termId: termId))
        _fontSize = State(initialValue: CGFloat(UserDefaults.standard.object(forKey: Self.fontKey) as? Double ?? 14))
    }

    private static let fontKey = "fv.termFontSize"

    var body: some View {
        VStack(spacing: 0) {
            stateBar
            TermHost(model: model, fontSize: $fontSize) { newSize in
                fontSize = newSize
                UserDefaults.standard.set(Double(newSize), forKey: Self.fontKey)
            }
        }
        .onAppear {
            // Size first, then attach: the initial cols/rows ride the connect URL.
            let cell = fontSize * 0.6
            let w = UIScreen.main.bounds.width - 16
            let h = UIScreen.main.bounds.height * 0.55
            model.resize(cols: max(10, Int(w / cell)), rows: max(4, Int(h / (fontSize * 1.2))))
            model.setVisible(true)
        }
        .onDisappear { model.setVisible(false) }
    }

    /// Connection state and the Take over toggle, over the top of the screen.
    private var stateBar: some View {
        HStack(spacing: 8) {
            switch model.state {
            case .connected:
                Label(model.takeover ? "taken over" : "watching", systemImage: "display")
                    .font(.caption2).foregroundStyle(.secondary)
            case .connecting:
                ProgressView().controlSize(.mini)
                Text("attaching…").font(.caption2).foregroundStyle(.secondary)
            case .reconnecting(let attempt):
                ProgressView().controlSize(.mini)
                Text("reconnecting \(attempt)…").font(.caption2).foregroundStyle(.secondary)
            case .closed(let why):
                Image(systemName: "exclamationmark.triangle").font(.caption2).foregroundStyle(.red)
                Text(why).font(.caption2).foregroundStyle(.red).lineLimit(1)
            case .idle:
                Text("").font(.caption2)
            }
            Spacer()
            Button(model.takeover ? "Release" : "Take over") { model.toggleTakeover() }
                .font(.caption.weight(.semibold))
                .disabled(model.state != .connected)
        }
        .padding(.horizontal).padding(.vertical, 4)
        .background(.bar)
    }
}

/// The SwiftTerm view as SwiftUI sees it. Layout changes resize the grid inside SwiftTerm, which
/// calls `sizeChanged` on the coordinator; input goes through `send(source:data:)`.
private struct TermHost: UIViewRepresentable {
    let model: TermSessionModel
    @Binding var fontSize: CGFloat
    /// A pinch reported a new font size (clamped); the SwiftUI side owns the state and persistence.
    var onFontPinch: (CGFloat) -> Void

    func makeUIView(context: Context) -> SwiftTerm.TerminalView {
        let view = SwiftTerm.TerminalView(frame: .zero,
                                          font: UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular))
        view.terminalDelegate = context.coordinator
        view.inputAccessoryView = KeyBar(termView: view)
        view.nativeBackgroundColor = .systemBackground
        view.nativeForegroundColor = .label
        view.caretColor = .label
        view.optionAsMetaKey = true
        context.coordinator.attach(view: view, model: model, onFontPinch: onFontPinch, fontSize: fontSize)
        // A pinch on the screen changes the font, not the size sent to the Mac.
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinch(_:)))
        view.addGestureRecognizer(pinch)
        return view
    }

    func updateUIView(_ view: SwiftTerm.TerminalView, context: Context) {
        context.coordinator.model = model
        context.coordinator.fontSize = fontSize
        let want = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        if view.font.pointSize != want.pointSize { view.font = want }
    }

    func makeCoordinator() -> Coordinator { Coordinator(fontSize: fontSize) }

    final class Coordinator: NSObject, TerminalViewDelegate {
        var model: TermSessionModel?
        var fontSize: CGFloat
        private var onFontPinch: ((CGFloat) -> Void)?
        private weak var view: SwiftTerm.TerminalView?

        init(fontSize: CGFloat) { self.fontSize = fontSize }

        func attach(view: SwiftTerm.TerminalView, model: TermSessionModel,
                    onFontPinch: @escaping (CGFloat) -> Void, fontSize: CGFloat) {
            self.view = view
            self.model = model
            self.onFontPinch = onFontPinch
            self.fontSize = fontSize
            // PTY output lands here on the main actor (the model's loop task is main-actor); the
            // delegate callbacks arrive on the main thread, which Swift cannot see — assumeIsolated.
            MainActor.assumeIsolated {
                model.onOutput = { data in
                    data.withUnsafeBytes { raw in view.feed(byteArray: ArraySlice(raw)) }
                }
            }
        }

        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            // UIKit calls this on the main thread; gesture state is main-actor-isolated in the SDK.
            // Capture self's fields as locals — a main-actor-isolated closure may not capture self.
            let fs = fontSize
            let cb = onFontPinch
            var next = fs
            MainActor.assumeIsolated {
                guard g.state == .changed else { return }
                next = min(26, max(10, fs * g.scale))
                g.scale = 1
            }
            guard next != fs else { return }
            fontSize = next
            cb?(next)
        }

        // MARK: TerminalViewDelegate

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            let model = self.model
            MainActor.assumeIsolated { model?.send(Data(data)) }
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            let model = self.model
            MainActor.assumeIsolated { model?.resize(cols: newCols, rows: newRows) }
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            guard let url = URL(string: link) else { return }
            MainActor.assumeIsolated { UIApplication.shared.open(url) }
        }
        func bell(source: TerminalView) {
            MainActor.assumeIsolated { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        }
        func clipboardCopy(source: TerminalView, content: Data) {
            UIPasteboard.general.string = String(decoding: content, as: UTF8.self)
        }
        func clipboardRead(source: TerminalView) -> Data? {
            UIPasteboard.general.string.map { Data($0.utf8) }
        }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}
