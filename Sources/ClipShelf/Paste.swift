import AppKit
import Carbon

enum ShelfAction: String {
    case copy = "复制"
    case paste = "粘贴"

    init(autoPaste: Bool, copyOnly: Bool = false) {
        self = autoPaste && !copyOnly ? .paste : .copy
    }
}

// Capture the clipboard generation at write time. Never queue a second ⌘V:
// macOS does not report whether the destination consumed a posted key event.
enum PasteDelivery {
    enum Focus {
        case returning, destination, elsewhere

        static func resolve<App: Equatable>(front: App?, sender: App, destination: App, active: Bool) -> Self {
            guard let front, front != sender else { return .returning }
            guard front == destination else { return .elsewhere }
            return active ? .destination : .returning
        }
    }
    enum Outcome { case posted, needsPermission, manual, cancelled }
    struct Snapshot {
        let focus: Focus
        let modifiersHeld: Bool
        let changeCount: Int
        let valid: Bool
    }

    @MainActor
    static func run(changeCount: Int,
                    snapshot: () -> Snapshot,
                    authorized: () -> Bool,
                    post: () -> Bool,
                    wait: () async throws -> Void = { try await Task.sleep(for: .milliseconds(35)) }) async -> Outcome {
        let deadline = ContinuousClock.now + .milliseconds(1250)
        var stable = false
        // The frontmost application can temporarily be nil during a Space change.
        // Require consecutive ready samples, including after the user releases ⌘1.
        for _ in 0..<34 {
            do { try await wait() } catch { return .cancelled }
            guard !Task.isCancelled else { return .cancelled }
            let state = snapshot()
            guard state.valid, state.changeCount == changeCount else { return .cancelled }
            guard state.focus != .elsewhere, ContinuousClock.now < deadline else { return .manual }
            let ready = state.focus == .destination && !state.modifiersHeld
            if ready && stable {
                guard authorized() else { return .needsPermission }
                // A permissions check may have taken time. Recheck immediately before posting.
                let final = snapshot()
                guard final.valid, final.changeCount == changeCount, !Task.isCancelled else { return .cancelled }
                guard final.focus == .destination, !final.modifiersHeld,
                      ContinuousClock.now < deadline else { return .manual }
                return post() ? .posted : .manual
            }
            stable = ready
        }
        return .manual
    }

    static func postCommandV(emit: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }) -> Bool {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return false }
        source.localEventsSuppressionInterval = 0
        let key = CGKeyCode(kVK_ANSI_V)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return false }
        down.flags = .maskCommand
        up.flags = .maskCommand
        emit(down)
        emit(up)
        return true
    }
}
