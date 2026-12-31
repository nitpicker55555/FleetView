import Foundation

/// Shared by the tree and the live card. A terminal may talk to a separate app-server,
/// so neither the hook environment nor a file descriptor in the pane is guaranteed.
public enum CodexRollout {
    public static func isSideChat(_ payload: [String: Any]) -> Bool {
        payload["thread_source"] as? String == "tui_side_chat"
    }

    /// Codex writes this separator as a user message before the first actual question.
    public static func isSideBoundary(_ text: String) -> Bool {
        text.hasPrefix("Side conversation boundary.\n\nEverything before this boundary is inherited history")
    }

    public static func isTUI(_ payload: [String: Any]) -> Bool {
        // A /side rollout also says source=cli, but it cannot identify a separate terminal.
        guard !isSideChat(payload), payload["parent_thread_id"] == nil,
              payload["thread_source"] as? String != "subagent" else { return false }
        let source = payload["source"] as? String
        // Legacy CLI omitted source. 0.179 uses the same source as an editor.
        return payload["source"] == nil || source == "cli"
            || (source == "vscode" && payload["originator"] as? String == "codex-tui")
    }

    public static func contentText(_ payload: [String: Any]) -> String {
        guard let blocks = payload["content"] as? [[String: Any]] else { return "" }
        return blocks.compactMap { b in
            (b["text"] as? String) ?? (b["input_text"] as? String) ?? (b["output_text"] as? String)
        }.filter { !$0.isEmpty }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func isRealUserText(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !t.isEmpty && !t.hasPrefix("<environment_context>") && !t.hasPrefix("<turn_aborted>")
    }

    /// Clipboard attachments are separate input_text blocks around an input_image.
    /// The wrapper contains a local path and can fill both lines of the card.
    private static func cardText(_ payload: [String: Any]) -> String {
        guard let blocks = payload["content"] as? [[String: Any]],
              blocks.contains(where: { $0["type"] as? String == "input_image" }) else {
            return contentText(payload)
        }
        let visible = blocks.filter { block in
            let text = (block["text"] as? String) ?? ""
            return !text.hasPrefix("<image name=") && text != "</image>"
        }
        let text = contentText(["content": visible])
        let typed = text.replacingOccurrences(of: #"\[Image #\d+\]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? (text.isEmpty ? "[Image]" : text) : typed
    }

    /// Keep the last complete line offset. A tool result can span many blocks, and an
    /// in-progress UTF-8 character at EOF must be read again after the next append.
    public struct Snapshot {
        public private(set) var working: Bool?
        public private(set) var prompt: String?
        public private(set) var bytes: UInt64 = 0
        private var offset: UInt64 = 0
        private var inode: UInt64?
        private var modified: Date?
        public init() {}

        public mutating func update(path: String, clean: (String) -> String? = { $0 }) throws {
            let attrs = try FileManager.default.attributesOfItem(atPath: path)
            let identity = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
            let time = attrs[.modificationDate] as? Date
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            if inode != identity || size < bytes || (size == bytes && modified != time) {
                self = Snapshot()
            }
            if size == bytes && offset == bytes { return }
            let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? file.close() }
            try file.seek(toOffset: offset)
            var remaining = size - offset
            var pending = Data()
            while remaining > 0, let block = try file.read(upToCount: Int(min(256_000, remaining))), !block.isEmpty {
                remaining -= UInt64(block.count)
                var start = block.startIndex
                while let end = block[start...].firstIndex(of: 10) {
                    let part = block[start..<end]
                    if pending.isEmpty {
                        consume(part, clean: clean)
                    } else {
                        pending.append(part)
                        consume(pending, clean: clean)
                        pending = Data()
                    }
                    start = end + 1
                }
                pending.append(block[start...])
                offset = size - remaining - UInt64(pending.count)
            }
            if !pending.isEmpty { consume(pending, clean: clean) }
            inode = identity
            modified = time
            bytes = size - remaining
        }

        private static let signals = ["task_started", "task_complete", "turn_aborted", "\"role\"", "user_message"]
            .map { Data($0.utf8) }

        private mutating func consume(_ data: Data, clean: (String) -> String?) {
            guard Self.signals.contains(where: { data.range(of: $0) != nil }),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let payload = obj["payload"] as? [String: Any],
                  let type = obj["type"] as? String, let kind = payload["type"] as? String else { return }
            let text: String
            switch (type, kind) {
            case ("event_msg", "task_started"): working = true; return
            case ("event_msg", "task_complete"), ("event_msg", "turn_aborted"): working = false; return
            case ("response_item", "message") where payload["role"] as? String == "user":
                text = CodexRollout.cardText(payload)
            case ("event_msg", "user_message"):
                text = payload["message"] as? String ?? ""
            default: return
            }
            if CodexRollout.isRealUserText(text), let typed = clean(text) {
                prompt = typed.replacingOccurrences(of: "\n", with: " ")
            }
        }
    }

    /// An exact UUID after resume is evidence even if it hasn't been written to for weeks.
    /// A UUID mentioned in a prompt, or the parent argument of a fork, is not.
    public static func resumedID(_ command: String) -> String? {
        let words = command.split(whereSeparator: { $0.isWhitespace })
        guard let i = words.firstIndex(where: { ["codex", "sp-codex"].contains((String($0) as NSString).lastPathComponent) }),
              words.count > i + 2, words[i + 1] == "resume" else { return nil }
        let id = String(words[i + 2]).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        return UUID(uuidString: id)?.uuidString.lowercased()
    }

    /// A single match in both directions. Multiple launches close together in one folder
    /// give insufficient evidence to assign the history of one card to the other.
    public static func unambiguousMatches(launches: [String: Date], starts: [String: Date]) -> [String: String] {
        var owners: [String: [String]] = [:]
        var choices: [String: [String]] = [:]
        for (card, at) in launches {
            for (id, start) in starts where (-2...12).contains(start.timeIntervalSince(at)) {
                owners[id, default: []].append(card)
                choices[card, default: []].append(id)
            }
        }
        return choices.compactMapValues { ids in
            guard ids.count == 1, let id = ids.first, owners[id]?.count == 1 else { return nil }
            return id
        }
    }

    public static func threadName(_ title: String) -> String? {
        guard let divider = title.range(of: " | ", options: .backwards) else { return nil }
        var name = String(title[..<divider.lowerBound])
        if let first = name.unicodeScalars.first, (0x2800...0x28ff).contains(first.value) {
            name.removeFirst()
        }
        name = name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    public static func approvalVisible(_ screen: String) -> Bool {
        let bottom = screen.split(separator: "\n").suffix(18).joined(separator: " ").lowercased()
        return bottom.contains("yes, proceed") && bottom.contains("no, and tell codex")
            && (bottom.contains("esc to cancel") || bottom.contains("enter to confirm"))
    }
}
