import AppKit
import ObjectiveC

/// Bridge to the private DFRFoundation framework that backs the Touch Bar's
/// Control Strip. Resolved with dlopen/dlsym so a missing symbol on a future
/// macOS degrades to a no-op instead of failing to launch.
enum DFR {
    private static let handle: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation",
        RTLD_NOW
    )

    private typealias ShowsCloseBoxFn = @convention(c) (Bool) -> Void
    private typealias SetPresenceFn = @convention(c) (CFString, Bool) -> Void

    static var isAvailable: Bool { handle != nil }

    static func showsCloseBoxWhenFrontMost(_ shows: Bool) {
        guard let handle,
              let sym = dlsym(handle, "DFRSystemModalShowsCloseBoxWhenFrontMost")
        else { return }
        unsafeBitCast(sym, to: ShowsCloseBoxFn.self)(shows)
    }

    /// Pins (or unpins) a registered system-tray item in the Control Strip so it
    /// stays visible no matter which app is frontmost.
    static func setControlStripPresence(_ identifier: NSTouchBarItem.Identifier, present: Bool) {
        guard let handle,
              let sym = dlsym(handle, "DFRElementSetControlStripPresenceForIdentifier")
        else { return }
        unsafeBitCast(sym, to: SetPresenceFn.self)(identifier.rawValue as CFString, present)
    }
}

extension NSTouchBarItem {
    /// `+[NSTouchBarItem addSystemTrayItem:]` — private, no header.
    static func addSystemTray(_ item: NSTouchBarItem) {
        let selector = NSSelectorFromString("addSystemTrayItem:")
        let cls: AnyObject = NSTouchBarItem.self
        guard NSTouchBarItem.self.responds(to: selector) else { return }
        _ = cls.perform(selector, with: item)
    }
}

extension NSTouchBar {
    /// The strip between the esc key and the Control Strip belongs to whichever
    /// app is frontmost. Owning it persistently means presenting a *system modal*
    /// Touch Bar — the same private call Pock and MTMR use to park themselves
    /// there. Three arguments, so `perform(_:with:)` can't reach it; go through
    /// the method's IMP instead.
    ///
    /// `placement: 1` leaves the Control Strip alone and takes only the app
    /// region. `placement: 0` claims the full width, Control Strip included.
    static func presentSystemModal(
        _ touchBar: NSTouchBar,
        placement: Int64,
        systemTrayItemIdentifier identifier: NSTouchBarItem.Identifier
    ) {
        typealias Present = @convention(c) (AnyObject, Selector, NSTouchBar, Int64, NSString) -> Void
        // Renamed in 10.14; the old name is still what ships on older systems.
        for name in [
            "presentSystemModalTouchBar:placement:systemTrayItemIdentifier:",
            "presentSystemModalFunctionBar:placement:systemTrayItemIdentifier:",
        ] {
            let selector = NSSelectorFromString(name)
            guard let method = class_getClassMethod(NSTouchBar.self, selector) else { continue }
            let present = unsafeBitCast(method_getImplementation(method), to: Present.self)
            present(NSTouchBar.self, selector, touchBar, placement, identifier.rawValue as NSString)
            return
        }
    }

    static func dismissSystemModal(_ touchBar: NSTouchBar) {
        typealias Dismiss = @convention(c) (AnyObject, Selector, NSTouchBar) -> Void
        for name in ["dismissSystemModalTouchBar:", "dismissSystemModalFunctionBar:"] {
            let selector = NSSelectorFromString(name)
            guard let method = class_getClassMethod(NSTouchBar.self, selector) else { continue }
            let dismiss = unsafeBitCast(method_getImplementation(method), to: Dismiss.self)
            dismiss(NSTouchBar.self, selector, touchBar)
            return
        }
    }
}
