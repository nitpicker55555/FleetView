import SwiftTerm
import UIKit

/// The accessory key bar above the software keyboard on the Terminal tab: the keys a phone
/// keyboard does not have. Each key sends its byte sequence through the terminal view (which routes
/// to `/term`'s PTY); Copy takes SwiftTerm's current selection.
final class KeyBar: UIView {
    private weak var termView: SwiftTerm.TerminalView?
    private var ctrlOn = false
    private let ctrlButton = UIButton(type: .system)

    init(termView: SwiftTerm.TerminalView) {
        self.termView = termView
        super.init(frame: CGRect(x: 0, y: 0, width: UIScreen.main.bounds.width, height: 44))
        backgroundColor = .secondarySystemBackground
        let keys: [(String, String, Selector)] = [
            ("esc", "\u{1b}", #selector(key(_:))),
            ("tab", "\t", #selector(key(_:))),
            ("\u{2303}C", "\u{03}", #selector(key(_:))),          // ctrl-C
            ("←", "\u{1b}[D", #selector(key(_:))),
            ("↓", "\u{1b}[B", #selector(key(_:))),
            ("↑", "\u{1b}[A", #selector(key(_:))),
            ("→", "\u{1b}[C", #selector(key(_:))),
            ("PgUp", "\u{1b}[5~", #selector(key(_:))),
            ("PgDn", "\u{1b}[6~", #selector(key(_:))),
            ("⏎", "\r", #selector(key(_:))),
        ]
        var buttons: [UIButton] = []
        for (title, _, action) in keys {
            let b = Self.makeButton(title: title, action: action, target: self)
            b.accessibilityLabel = title
            buttons.append(b)
        }
        // ctrl toggle: arms control for the NEXT key tapped on the bar (letter keys arrive through
        // the software keyboard, where SwiftTerm's controlModifier applies instead).
        ctrlButton.setTitle("\u{2303}", for: .normal)
        ctrlButton.addTarget(self, action: #selector(toggleCtrl), for: .touchUpInside)
        ctrlButton.accessibilityLabel = "Control"
        buttons.insert(ctrlButton, at: 2)
        let copy = Self.makeButton(title: "copy", action: #selector(copySelection), target: self)
        buttons.append(copy)
        let hide = Self.makeButton(title: "⌄", action: #selector(hideKeyboard), target: self)
        buttons.append(hide)

        let stack = UIStackView(arrangedSubviews: buttons)
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 44)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private static func makeButton(title: String, action: Selector, target: AnyObject) -> UIButton {
        let b = UIButton(type: .system)
        b.setTitle(title, for: .normal)
        b.titleLabel?.font = .monospacedSystemFont(ofSize: 14, weight: .medium)
        b.backgroundColor = .tertiarySystemBackground
        b.layer.cornerRadius = 6
        b.addTarget(target, action: action, for: .touchUpInside)
        return b
    }

    @objc private func key(_ sender: UIButton) {
        guard let title = sender.currentTitle,
              var seq = Self.sequences[title] ?? sender.accessibilityLabel.flatMap({ Self.sequences[$0] }) else { return }
        if ctrlOn, seq.count == 1, let scalar = seq.unicodeScalars.first, (0x40...0x7f).contains(scalar.value) {
            // A bare letter armed with ctrl becomes its control byte (A → 0x01 … Z → 0x1A).
            seq = String(UnicodeScalar(UInt8(scalar.value & 0x1f)))
        }
        ctrlOn = false
        ctrlButton.backgroundColor = .tertiarySystemBackground
        ctrlButton.setTitleColor(.systemBlue, for: .normal)
        termView?.send(txt: seq)
    }

    /// The byte sequences behind each key's title.
    private static let sequences: [String: String] = [
        "esc": "\u{1b}", "tab": "\t", "\u{2303}C": "\u{03}",
        "←": "\u{1b}[D", "↓": "\u{1b}[B", "↑": "\u{1b}[A", "→": "\u{1b}[C",
        "PgUp": "\u{1b}[5~", "PgDn": "\u{1b}[6~", "⏎": "\r",
    ]

    @objc private func toggleCtrl() {
        ctrlOn.toggle()
        ctrlButton.backgroundColor = ctrlOn ? .systemBlue : .tertiarySystemBackground
        ctrlButton.setTitleColor(ctrlOn ? .white : .systemBlue, for: .normal)
    }

    @objc private func copySelection() {
        if let text = termView?.getSelection(), !text.isEmpty {
            UIPasteboard.general.string = text
        }
    }

    @objc private func hideKeyboard() {
        _ = termView?.resignFirstResponder()
    }
}
