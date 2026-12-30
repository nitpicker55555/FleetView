import Foundation

/// Command lines, both ways: which adapter's CLI a typed line starts, and a list of arguments as a
/// line that can be typed.
public enum AgentCommandLine {

    // MARK: - Reading one

    /// The first of `commands` the line starts, with the arguments given to it.
    ///
    /// Only a word in command position counts — `grep mycli README.md` starts grep — but people
    /// start these CLIs through a runner as often as not, so `uv run mycli` and
    /// `npx -y @scope/mycli@latest` are looked through.
    public static func launched(by line: String, commands: Set<String>) -> (command: String, arguments: [String])? {
        for words in simpleCommands(in: line) {
            var i = 0
            while i < words.count, isAssignment(words[i]) || prefixes.contains(leaf(words[i])) { i += 1 }
            guard i < words.count else { continue }
            if let sub = runners[leaf(words[i])] {
                if sub.isEmpty { i += 1 }
                else if i + 1 < words.count, sub.contains(words[i + 1]) { i += 2 }
                // The runner's own options. One without "=" may take the next word as its value,
                // `uv run --project ../x mycli`, so that word is passed over if it is not ours.
                while i < words.count {
                    if commands.contains(package(words[i])) { break }
                    if words[i].hasPrefix("-") || (i > 0 && words[i - 1].hasPrefix("-") && !words[i - 1].contains("=")) { i += 1 }
                    else { break }
                }
                guard i < words.count else { continue }
            }
            let word = package(words[i])
            if commands.contains(word) { return (word, Array(words[(i + 1)...])) }
        }
        return nil
    }

    private static let prefixes: Set<String> = ["exec", "command", "noglob", "nohup", "env", "time", "caffeinate"]
    /// What runs a CLI by name, and the subcommand that does it (empty: none needed).
    private static let runners: [String: Set<String>] = [
        "uv": ["run"], "uvx": [], "npx": [], "bunx": [], "pipx": ["run"], "poetry": ["run"],
        "pnpm": ["dlx", "exec"], "yarn": ["dlx", "exec"], "bun": ["x"],
    ]

    private static func leaf(_ word: String) -> String { (word as NSString).lastPathComponent }

    /// `@scope/name@latest` → `name`; a path → its last component.
    private static func package(_ word: String) -> String {
        let name = leaf(word)
        guard let at = name.lastIndex(of: "@"), at != name.startIndex else { return name }
        return String(name[..<at])
    }

    private static func isAssignment(_ word: String) -> Bool {
        word.range(of: "^[A-Za-z_][A-Za-z0-9_]*=", options: .regularExpression) != nil
    }

    /// The line cut at `&&`, `|`, `;` and their kin, each piece as words with its quotes taken off.
    /// Enough of a shell to find a command word; expansions are left as they were typed.
    static func simpleCommands(in line: String) -> [[String]] {
        var commands: [[String]] = [], words: [String] = []
        var word = "", inWord = false, quote: Character?
        func endWord() { if inWord { words.append(word) }; word = ""; inWord = false }
        func endCommand() { endWord(); if !words.isEmpty { commands.append(words) }; words = [] }
        var i = line.startIndex
        while i < line.endIndex {
            let c = line[i]
            if let q = quote {
                if c == q { quote = nil } else { word.append(c) }
            } else if c == "'" || c == "\"" {
                quote = c; inWord = true
            } else if c == "\\" {
                i = line.index(after: i)
                if i < line.endIndex { word.append(line[i]); inWord = true } else { break }
            } else if ";&|(){}\n".contains(c), !inWord || !"{}".contains(c) {
                endCommand()
            } else if c == " " || c == "\t" {
                endWord()
            } else {
                word.append(c); inWord = true
            }
            i = line.index(after: i)
        }
        endCommand()
        return commands
    }

    // MARK: - Writing one

    /// Arguments as a line to type into a shell. Quoted only where needed: the person whose terminal
    /// it is typed into reads it.
    public static func line(_ argv: [String]) -> String { argv.map(quoted).joined(separator: " ") }

    public static func quoted(_ word: String) -> String {
        // A leading "=" is zsh's own expansion (`=ls`), hence not in the first class.
        if word.range(of: "^[A-Za-z0-9_@+:,./-][A-Za-z0-9_@+=:,./-]*$", options: .regularExpression) != nil { return word }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Why `argv` cannot be typed into someone's shell, or nil if it can.
    ///
    /// A control character is the one thing quoting does not make safe: the line reaches the shell
    /// as keystrokes, so an Escape or a Return inside a quoted word is still pressed.
    public static func problem(with argv: [String]) -> String? {
        guard let command = argv.first else { return "is empty" }
        if argv.count > 64 || argv.reduce(0, { $0 + $1.utf8.count + 1 }) > 8192 { return "is longer than 64 words or 8 KB" }
        if argv.contains(where: hasControls) { return "has a control character in it" }
        if !isPlainWord(command), !command.hasPrefix("/") { return "must start with a command name or an absolute path, not \"\(command)\"" }
        return nil
    }

    static func hasControls(_ s: String) -> Bool { s.unicodeScalars.contains { $0.properties.generalCategory == .control } }

    static func isPlainWord(_ s: String) -> Bool {
        s.range(of: "^[A-Za-z0-9_][A-Za-z0-9._+-]*$", options: .regularExpression) != nil
    }
}
