import FleetViewClient
import Foundation
import Observation

/// The Macs this phone has paired with, and which one is on screen.
///
/// Kept as one small JSON file in Application Support (tokens are not in it — see `Keychain`).
/// Saved on every change: there are a handful of Macs, and losing a pairing to a crash means
/// walking back to the Mac to scan again.
@MainActor @Observable
final class MacList {
    private(set) var macs: [PairedMac] = []
    var selectedId: String? {
        didSet { if selectedId != oldValue { save() } }
    }

    var selected: PairedMac? {
        macs.first { $0.id == selectedId } ?? macs.first
    }

    private let file: URL

    init(file: URL = MacList.defaultFile) {
        self.file = file
        load()
    }

    static var defaultFile: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("macs.json")
    }

    /// Add or replace (pairing again with the same Mac replaces its row and token).
    func add(_ mac: PairedMac, token: String) {
        Keychain.setToken(token, for: mac.id)
        macs.removeAll { $0.id == mac.id }
        macs.append(mac)
        selectedId = mac.id
        save()
    }

    /// What the connection learned (new addresses, the route that worked) — kept for next launch.
    func update(_ mac: PairedMac) {
        guard let i = macs.firstIndex(where: { $0.id == mac.id }), macs[i] != mac else { return }
        macs[i] = mac
        save()
    }

    func remove(_ id: String) {
        Keychain.removeToken(for: id)
        macs.removeAll { $0.id == id }
        if selectedId == id { selectedId = macs.first?.id }
        save()
    }

    // MARK: -

    private struct Body: Codable {
        var macs: [PairedMac]
        var selectedId: String?
    }

    private func load() {
        guard let data = try? Data(contentsOf: file) else { return }
        // A file this build cannot read is left alone rather than replaced by an empty list on the
        // next save — the same lesson as the Mac's state.json (docs/design/2026-08-19-state-json-wipe.md).
        guard let body = try? JSONDecoder.fleet.decode(Body.self, from: data) else {
            readOnly = true
            return
        }
        macs = body.macs
        selectedId = body.selectedId
    }

    private var readOnly = false

    private func save() {
        guard !readOnly else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder.fleet.encode(Body(macs: macs, selectedId: selectedId))
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            print("FleetView: saving macs.json failed: \(error)")
        }
    }
}

extension JSONEncoder {
    static let fleet: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()
}

extension JSONDecoder {
    static let fleet: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
