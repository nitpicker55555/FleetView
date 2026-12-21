import AppKit
import Combine
import SwiftUI

/// A scroll event should never invalidate the dashboard it is moving. Only background
/// drawing and live counters consult this queue. Input, prompts and status stay immediate.
@MainActor
final class BoardScroll {
    private struct Pending {
        let owner: ObjectIdentifier
        let deadline: TimeInterval
        let draw: () -> Void
    }

    private var quietAt: TimeInterval = 0
    private var pending: [Pending] = []
    private var scheduled = false
    private var nextSlot: TimeInterval = 0

    func moved() {
        // Includes momentum. A trackpad can send the last finger-up event long before
        // the content stops moving.
        quietAt = CACurrentMediaTime() + 0.12
    }

    /// One pending draw per view, however many lines it receives. Keep partly visible
    /// terminals readable during a long scroll, then drain the tail over separate frames.
    func deferDisplay(of owner: AnyObject, maxDelay: TimeInterval = .infinity,
                      draw: @escaping () -> Void) -> Bool {
        let now = CACurrentMediaTime()
        let key = ObjectIdentifier(owner)
        if pending.contains(where: { $0.owner == key }) { return true }
        guard now < quietAt else { return false }
        pending.append(Pending(owner: key, deadline: now + maxDelay, draw: draw))
        schedule()
        return true
    }

    func cancel(_ owner: AnyObject) {
        pending.removeAll { $0.owner == ObjectIdentifier(owner) }
    }

    private func schedule() {
        guard !scheduled, !pending.isEmpty else { return }
        scheduled = true
        let due = pending.reduce(quietAt) { min($0, $1.deadline) }
        let delay = max(0, max(nextSlot, due) - CACurrentMediaTime())
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.scheduled = false
            let now = CACurrentMediaTime()
            if let i = self.pending.firstIndex(where: { now >= self.quietAt || now >= $0.deadline }) {
                self.nextSlot = now + 0.025
                self.pending.remove(at: i).draw()
            }
            self.schedule()
        }
    }
}

/// One invalidation per card or project. The model stays authoritative, including
/// while the presentation of a number is deferred.
final class FigureSignal: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
}

struct LiveFigures<Content: View>: View {
    @ObservedObject var signal: FigureSignal
    @ViewBuilder var content: () -> Content

    var body: some View { content() }
}
