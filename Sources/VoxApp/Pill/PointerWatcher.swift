import AppKit

/// The pointer's position, for the two things that need it outside their
/// own panel: the hairline's 80 pt brightening and a scrolling live
/// bubble's hover gate. A tracking area can't do either. It only sees the
/// pointer inside its own window, and a click-through window gets no
/// tracking events at all.
///
/// One mouse-moved monitor pair (global and local) that reads only the
/// pointer's position, never keys or clicks. It runs only while some
/// client asks for it (`PillProximity.watchesPointer`,
/// `BubbleMouse.watchesPointer`), and stops when none does.
@MainActor
final class PointerWatcher {
    static let shared = PointerWatcher()

    private var clients: [ObjectIdentifier: (NSPoint) -> Void] = [:]
    private var monitors: [Any] = []

    var isRunning: Bool { !monitors.isEmpty }

    /// Starts (or keeps) calling `handler` with the pointer's position on
    /// each move, and once now.
    func watch(_ client: AnyObject, _ handler: @escaping (NSPoint) -> Void) {
        let isNew = clients[ObjectIdentifier(client)] == nil
        clients[ObjectIdentifier(client)] = handler
        if monitors.isEmpty { start() }
        if isNew { handler(NSEvent.mouseLocation) }
    }

    func stop(_ client: AnyObject) {
        guard clients.removeValue(forKey: ObjectIdentifier(client)) != nil else { return }
        if clients.isEmpty { stopMonitors() }
    }

    private func start() {
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.moved() }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.moved() }
            return event
        }) { monitors.append(local) }
    }

    private func stopMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }

    private func moved() {
        let location = NSEvent.mouseLocation
        for handler in clients.values { handler(location) }
    }
}
