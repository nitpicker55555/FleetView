import Foundation

/// The control messages on `/term` (the terminal WebSocket). Binary frames in both directions are
/// raw PTY bytes; text frames are one of these.
public struct TermControl: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// Resize the PTY: applied with TIOCSWINSZ on the master, so the `tmux attach` client gets
        /// SIGWINCH and redraws at the new size.
        case resize
    }

    public let t: Kind
    public let cols: Int?
    public let rows: Int?

    public init(t: Kind, cols: Int? = nil, rows: Int? = nil) {
        self.t = t; self.cols = cols; self.rows = rows
    }

    public static func resize(cols: Int, rows: Int) -> TermControl {
        TermControl(t: .resize, cols: cols, rows: rows)
    }
}
