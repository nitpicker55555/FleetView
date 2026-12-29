import FleetViewClient
import Foundation
import Observation
import UserNotifications

/// Local notifications from the stream's `attn` doorbell events, and the attention list behind the
/// Inbox tab. Push needs a paid account (docs/design/2026-12-25-ios-client.md, "Without a paid
/// developer account"), so for now: `attn` events schedule a local notification while the app is in
/// the foreground or its brief background window, and returning to the foreground gets one summary
/// ("N cards finished while you were away"). A notification opens the card it was about, through
/// `fleetview://card?m=<machineId>&id=<cardId>`.
@MainActor @Observable
final class Notifier {
    struct Entry: Identifiable, Codable, Equatable {
        let id: String                  // machineId + cardId + attn + at
        let machineId: String
        let cardId: String
        let attn: StreamEvent.Attention
        let name: String
        let prompt: String
        let at: Date
        var seen: Bool
    }

    private(set) var entries: [Entry] = []
    /// The settings toggle; the system permission is asked once, on first use.
    var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.enabledKey) }
    }

    var appActive = false
    private var awayFinished = 0
    private let center = UNUserNotificationCenter.current()
    /// Stands between UNUserNotificationCenter and this store (the center keeps its delegate).
    let delegate = NotificationDelegate()
    /// Set by the app: where a notification tap (or a fleetview://card link) should go.
    var onOpenCard: ((String, String) -> Void)?

    private static let enabledKey = "fv.notificationsEnabled"
    private static let fileName = "attention.json"

    init() {
        enabled = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
        delegate.owner = self
        center.delegate = delegate
        load()
    }

    /// Ask once; the Settings toggle controls scheduling, this controls the system prompt.
    func requestAuthorization() {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    // MARK: - Events

    /// An `attn` doorbell event: recorded for the Inbox, and notified when enabled.
    func attn(_ event: StreamEvent, machineId: String) {
        guard let id = event.id, let attn = event.attn else { return }
        let entry = Entry(id: machineId + ":" + id + ":" + attn.rawValue + ":" + ISO8601DateFormatter().string(from: Date()),
                          machineId: machineId, cardId: id, attn: attn,
                          name: event.name ?? id, prompt: event.prompt ?? "", at: Date(), seen: appActive)
        entries.removeAll { $0.id == entry.id }
        entries.append(entry)
        if entries.count > 200 { entries = Array(entries.suffix(200)) }
        save()
        if !appActive, attn == .finished { awayFinished += 1 }
        guard enabled else { return }
        let content = UNMutableNotificationContent()
        content.title = entry.name
        content.body = Self.body(attn: attn, prompt: entry.prompt)
        content.sound = .default
        content.userInfo = ["m": machineId, "card": id]
        let request = UNNotificationRequest(identifier: entry.id, content: content, trigger: nil)
        center.add(request)
    }

    /// Foreground: one summary for everything that finished while the app was away.
    func becameActive() {
        appActive = true
        if awayFinished > 0 {
            let n = awayFinished
            awayFinished = 0
            guard enabled else { return }
            let content = UNMutableNotificationContent()
            content.title = n == 1 ? "A card finished while you were away" : "\(n) cards finished while you were away"
            content.sound = .default
            center.add(UNNotificationRequest(identifier: "fv.away.\(UUID().uuidString)", content: content, trigger: nil))
        }
    }

    func wentToBackground() { appActive = false }

    // MARK: - Inbox

    func entries(for machineId: String) -> [Entry] {
        entries.filter { $0.machineId == machineId }.reversed()
    }

    func unseenCount(for machineId: String) -> Int {
        entries.filter { $0.machineId == machineId && !$0.seen }.count
    }

    func markSeen(_ machineId: String) {
        var changed = false
        for i in entries.indices where entries[i].machineId == machineId && !entries[i].seen {
            entries[i].seen = true
            changed = true
        }
        if changed { save() }
    }

    private static func body(attn: StreamEvent.Attention, prompt: String) -> String {
        let what: String
        switch attn {
        case .needsYou: what = "needs you"
        case .finished: what = "finished"
        case .exited: what = "exited"
        }
        return prompt.isEmpty ? what : what + " — " + prompt
    }

    // MARK: - Persistence

    private func file() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Self.fileName)
    }

    private func load() {
        guard let data = try? Data(contentsOf: file()),
              let list = try? JSONDecoder.fleet.decode([Entry].self, from: data) else { return }
        // Unread is unread: entries that arrived while the app was not running stay unseen.
        entries = list
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: file().deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder.fleet.encode(entries).write(to: file(), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            print("FleetView: saving attention.json failed: \(error)")
        }
    }
}

/// `UNUserNotificationCenter`'s delegate, kept separate because the center calls it off the main
/// actor. `willPresent` is what makes a notification show while the app is in front.
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    weak var owner: Notifier?

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        // Pull the two Sendable strings out before crossing to the main actor.
        let info = response.notification.request.content.userInfo
        let m = info["m"] as? String
        let card = info["card"] as? String
        if let owner, let m, let card {
            MainActor.assumeIsolated { owner.onOpenCard?(m, card) }
        }
        completionHandler()
    }
}
