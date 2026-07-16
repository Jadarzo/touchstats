import AppKit

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate

// Must stay .regular through launch: an .accessory app's system-tray item is
// silently dropped by the Touch Bar. AppDelegate demotes to .accessory only
// after the Control Strip item is registered.
application.setActivationPolicy(.regular)
application.run()
