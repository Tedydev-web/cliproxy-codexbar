import AppKit
import Carbon.HIToolbox

final class MenuRefreshShortcut {
    private static let peekMode = RunLoop.Mode("com.tedydev.orbitermenubar.refresh-peek")
    private static let trackingMode = CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString)
    private var observer: CFRunLoopObserver?
    private var armed = false
    private var keyDownCount: UInt32 = 0
    private var pendingPeeks = 0

    func start(refresh: @escaping () -> Void) {
        stop()
        let loop = CFRunLoopGetMain()
        keyDownCount = Self.keyDownCounter
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeSources.rawValue, true, 0) {
            [weak self] _, _ in
            guard let self, self.armed, self.shouldPeek() else { return }
            var requested = false
            while let event = NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: Self.peekMode, dequeue: false) {
                guard Self.matches(event),
                      NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: Self.peekMode, dequeue: true) != nil else { break }
                requested = requested || !event.isARepeat
            }
            if requested {
                RunLoop.main.perform(inModes: [.eventTracking, .default]) { refresh() }
            }
        }
        self.observer = observer
        CFRunLoopAddObserver(loop, observer, Self.trackingMode)
        RunLoop.main.perform(inModes: [.eventTracking]) { [weak self] in
            guard self?.observer === observer else { return }
            self?.armed = true
        }
        CFRunLoopWakeUp(loop)
    }

    func stop() {
        armed = false
        pendingPeeks = 0
        if let observer {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, Self.trackingMode)
            self.observer = nil
        }
    }

    static func matches(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command else { return false }
        return event.charactersIgnoringModifiers?.lowercased() == "r"
    }

    private static var keyDownCounter: UInt32 {
        CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown)
    }

    private func shouldPeek() -> Bool {
        let count = Self.keyDownCounter
        if keyDownCount != count {
            keyDownCount = count
            pendingPeeks = 2
        }
        if pendingPeeks > 0 {
            pendingPeeks -= 1
            return true
        }
        return Self.hasQueuedKeyDown()
    }

    private static func hasQueuedKeyDown() -> Bool {
        FindSpecificEventInQueue(GetMainEventQueue(), { event, _ in
            guard GetEventClass(event) == kEventClassKeyboard else { return false }
            switch Int(GetEventKind(event)) {
            case kEventRawKeyDown, kEventRawKeyRepeat: return true
            default: return false
            }
        }, nil) != nil
    }
}

final class RefreshableStatusMenu: NSMenu {
    var onRefresh: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let onRefresh, MenuRefreshShortcut.matches(event) {
            if !event.isARepeat { onRefresh() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
