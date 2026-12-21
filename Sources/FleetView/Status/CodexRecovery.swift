import FleetViewFiles
import Foundation

/// Older builds saved "codex" on the card without its thread. Reconstruct only
/// unambiguous launches. An unmatched picker or a silent launch has no safe default.
enum CodexRecovery {
    private struct Launch {
        let card: UUID
        let date: Date
        let resume: String?
    }

    static func recover(_ missing: Set<UUID>) -> [UUID: String] {
        let files = (try? FileManager.default.contentsOfDirectory(at: FV.logsDir, includingPropertiesForKeys: nil)) ?? []
        var groups: [AgentHome: [String: [Launch]]] = [:]
        let key = Data("fleetview.shell.command_started".utf8)
        for file in files where file.lastPathComponent.hasPrefix("audit-") && file.pathExtension == "jsonl" {
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { continue }
            var start = data.startIndex
            while start < data.endIndex {
                let end = data[start...].firstIndex(of: 10) ?? data.endIndex
                let line = data[start..<end]
                start = end + 1
                guard line.range(of: key) != nil,
                      let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      obj["event.name"] as? String == "fleetview.shell.command_started",
                      let target = obj["fleetview.target"] as? [String: Any],
                      let terminal = target["terminal.id"] as? String, let card = UUID(uuidString: terminal),
                      let payload = obj["fleetview.data"] as? [String: Any],
                      let command = payload["cmd.line"] as? String,
                      let home = AgentHome.launched(by: command), home.kind == .codex,
                      let folder = payload["cmd.cwd"] as? String,
                      let stamp = obj["@timestamp"] as? String, let date = CodexSession.date(stamp) else { continue }
                let resume = CodexRollout.resumedID(command)
                guard resume != nil || command == home.command else { continue }
                groups[home, default: [:]][folder, default: []].append(Launch(card: card, date: date, resume: resume))
            }
        }

        var recovered: [UUID: (Date, String)] = [:]
        for (home, folders) in groups {
            let roots = AgentHome.roots(.codex).filter { $0.homes.contains(home) }.map(\.url)
            for (folder, launches) in folders where launches.contains(where: { missing.contains($0.card) }) {
                let metas = CodexTree.sessions(cwd: folder, roots: roots).filter { $0.isTUI }
                var starts: [String: Date] = [:]
                for m in metas where m.sid == m.rolloutId { starts[m.sid] = CodexSession.date(m.started) }
                var dates: [String: Date] = [:]
                for (i, launch) in launches.enumerated() where launch.resume == nil { dates[String(i)] = launch.date }
                let matches = CodexRollout.unambiguousMatches(launches: dates, starts: starts)
                for (i, launch) in launches.enumerated() where missing.contains(launch.card) {
                    guard launch.date > (recovered[launch.card]?.0 ?? .distantPast),
                          let sid = launch.resume ?? matches[String(i)],
                          let path = metas.last(where: { $0.sid == sid })?.path else { continue }
                    recovered[launch.card] = (launch.date, path)
                }
            }
        }
        return recovered.mapValues { $0.1 }
    }
}
