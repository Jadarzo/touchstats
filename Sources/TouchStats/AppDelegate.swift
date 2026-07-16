import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSTouchBarDelegate {
    private static let itemIdentifier = NSTouchBarItem.Identifier(
        "com.max.touchstats.controlstrip"
    )
    /// The full widget lives inside the presented modal's touch bar under this id.
    private static let widgetIdentifier = NSTouchBarItem.Identifier(
        "com.max.touchstats.widget"
    )
    /// The close (X) button shown alongside the widget in the modal.
    private static let closeIdentifier = NSTouchBarItem.Identifier(
        "com.max.touchstats.close"
    )

    /// 1 = app region only (esc → Control Strip). 0 = the whole bar.
    private static var placement: Int64 {
        Int64(ProcessInfo.processInfo.environment["TOUCHSTATS_PLACEMENT"] ?? "") ?? 1
    }

    /// Live in the Control Strip (right side) with a collapsed glyph that taps open
    /// into the full card — the default, since it leaves the frontmost app's own
    /// Touch Bar controls alone. Set `TOUCHSTATS_CONTROLSTRIP=0` to instead squat
    /// the app region with the full card always shown (which covers app controls).
    private static var useControlStrip: Bool {
        ProcessInfo.processInfo.environment["TOUCHSTATS_CONTROLSTRIP"] != "0"
    }

    private let renderer = StatsRenderer()
    /// The small glyph shown while collapsed in the Control Strip.
    private let collapsedRenderer = StatsRenderer()
    private var button: NSButton?
    /// The tappable Control Strip glyph that presents the full widget.
    private var collapsedButton: NSButton?
    private var touchBarItem: NSCustomTouchBarItem?
    private var closeItem: NSCustomTouchBarItem?
    /// The glyph pinned in the Control Strip (kept so it can be re-pinned).
    private var controlStripItem: NSCustomTouchBarItem?
    private var systemTouchBar: NSTouchBar?
    private var statusItem: NSStatusItem?
    private var expanded = false

    private let cpu = CPUSampler()
    private let network = NetworkSampler()
    private let smc = SMC()
    private let claude = ClaudeUsageSampler()

    private var snapshot = Snapshot()
    private var fastTimer: Timer?
    private var slowTimer: Timer?
    private var ticks = 0

    private static let historyLength = 40

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard DFR.isAvailable else {
            fatalError("DFRFoundation unavailable — this build needs a Touch Bar Mac.")
        }

        installStatusItem()
        installTouchBarItem()

        // Rates need two samples to mean anything; take the throwaway one now so
        // the first frame the user sees is already correct.
        _ = cpu.sample()
        _ = network.sample()

        fastTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        slowTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            self?.refreshClaude()
        }
        refreshClaude()
        tick()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let systemTouchBar { NSTouchBar.dismissSystemModal(systemTouchBar) }
        DFR.setControlStripPresence(Self.itemIdentifier, present: false)
    }

    // MARK: - Touch Bar

    /// The Control Strip (right of the bar) is the easy place to live, but the
    /// user wants the widget next to esc — the *app region*, which normally
    /// belongs to the frontmost app. Squatting there means presenting a system
    /// modal Touch Bar and re-presenting it whenever another app takes the bar.
    private func installTouchBarItem() {
        if Self.useControlStrip {
            installControlStripButton()
        } else {
            installAppRegionModal()
        }
        hideDockIconIfItemSurvives()
    }

    /// Builds the full-size widget button that both modes display — app region
    /// shows it directly, the Control Strip shows it as the tapped-open modal.
    private func makeWidgetButton() -> NSButton {
        let button = NSButton(image: renderer.image(), target: nil, action: nil)
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.bezelStyle = .regularSquare
        // The Control Strip hands out a fixed-width slot and scales the image down
        // to fit it — a wider image just gets squeezed smaller. Draw at native size
        // instead so the numbers stay full height.
        button.imageScaling = .scaleNone
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: renderer.totalWidth),
            button.heightAnchor.constraint(equalToConstant: StatsRenderer.height),
        ])
        self.button = button
        return button
    }

    private func installAppRegionModal() {
        let item = NSCustomTouchBarItem(identifier: Self.itemIdentifier)
        item.view = makeWidgetButton()
        touchBarItem = item

        let bar = NSTouchBar()
        bar.delegate = self
        bar.defaultItemIdentifiers = [Self.itemIdentifier]
        systemTouchBar = bar

        // Without this the strip gets an X button that would let a stray tap
        // evict the widget.
        DFR.showsCloseBoxWhenFrontMost(false)

        NSTouchBarItem.addSystemTray(item)
        // The tray registration stays: it's what the system modal bar anchors
        // to, even with the Control Strip icon itself hidden.
        DFR.setControlStripPresence(Self.itemIdentifier, present: false)
        presentModal()
        observeAppSwitches()
    }

    /// A tappable collapsed glyph pinned in the Control Strip. Tapping it presents
    /// the full widget as a system modal with a close box — the private
    /// Control-Strip pinning can't auto-expand a popover, so we drive the modal
    /// ourselves. This is the expand-on-tap behaviour, and it leaves the frontmost
    /// app's own controls alone until the user asks for the widget.
    private func installControlStripButton() {
        collapsedRenderer.compact = true

        // The full widget, shown as a system modal when the glyph is tapped. The
        // modal's own close box won't show under the private Control-Strip pinning,
        // so we add our own X button beside the widget instead.
        let widget = NSCustomTouchBarItem(identifier: Self.widgetIdentifier)
        widget.view = makeWidgetButton()
        touchBarItem = widget
        closeItem = makeCloseItem()

        let bar = NSTouchBar()
        bar.delegate = self
        // Flexible spaces on both sides center the widget in the bar; the close
        // button stays pinned to the right edge.
        bar.defaultItemIdentifiers = [
            .flexibleSpace, Self.widgetIdentifier, .flexibleSpace, Self.closeIdentifier,
        ]
        systemTouchBar = bar

        let glyph = NSButton(
            image: collapsedRenderer.image(), target: self, action: #selector(toggleExpanded)
        )
        glyph.isBordered = false
        glyph.imagePosition = .imageOnly
        glyph.bezelStyle = .regularSquare
        glyph.imageScaling = .scaleNone
        glyph.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            glyph.widthAnchor.constraint(equalToConstant: collapsedRenderer.totalWidth),
            glyph.heightAnchor.constraint(equalToConstant: StatsRenderer.height),
        ])
        collapsedButton = glyph

        let glyphItem = NSCustomTouchBarItem(identifier: Self.itemIdentifier)
        glyphItem.view = glyph
        controlStripItem = glyphItem

        NSTouchBarItem.addSystemTray(glyphItem)
        DFR.setControlStripPresence(Self.itemIdentifier, present: true)
    }

    /// The gray X button that dismisses the expanded widget, matching the system's
    /// expanded-control-strip close box.
    private func makeCloseItem() -> NSCustomTouchBarItem {
        let item = NSCustomTouchBarItem(identifier: Self.closeIdentifier)
        let symbol = NSImage(
            systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close"
        )
        let button = NSButton(image: symbol ?? NSImage(), target: self, action: #selector(collapse))
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.imagePosition = .imageOnly
        button.contentTintColor = NSColor.secondaryLabelColor
        item.view = button
        return item
    }

    @objc private func toggleExpanded() {
        if expanded { collapse() } else { presentModal() }
    }

    @objc private func collapse() {
        guard let systemTouchBar else { return }
        NSTouchBar.dismissSystemModal(systemTouchBar)
        expanded = false
        // Presenting the modal consumes the pinned tray glyph as its anchor;
        // dismissing doesn't put it back, so re-pin it or the Control Strip is left
        // empty with no way to reopen the widget.
        if let controlStripItem { NSTouchBarItem.addSystemTray(controlStripItem) }
        DFR.setControlStripPresence(Self.itemIdentifier, present: true)
    }

    private func presentModal() {
        guard let systemTouchBar else { return }
        NSTouchBar.presentSystemModal(
            systemTouchBar, placement: Self.placement,
            systemTrayItemIdentifier: Self.itemIdentifier
        )
        expanded = true
    }

    /// Activating an app hands it the bar, which knocks ours out. Claim it back —
    /// but only in app-region mode, where the widget is meant to be always-on.
    private func observeAppSwitches() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.presentModal()
        }
    }

    func touchBar(
        _ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier
    ) -> NSTouchBarItem? {
        switch identifier {
        case Self.itemIdentifier, Self.widgetIdentifier: return touchBarItem
        case Self.closeIdentifier: return closeItem
        default: return nil
        }
    }

    /// Registering as an .accessory app gets the item dropped, so the app
    /// launches .regular and demotes itself once the item is in place. If the
    /// demotion turns out to also drop it, stay .regular — a stray Dock icon
    /// beats an invisible widget.
    private func hideDockIconIfItemSurvives() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            NSApp.setActivationPolicy(.accessory)
            // App-region mode is always-on, so re-assert it after demotion. Control
            // Strip mode stays collapsed until the glyph is tapped.
            if !Self.useControlStrip { self.presentModal() }
        }
    }

    private func redraw() {
        renderer.snapshot = snapshot
        button?.image = renderer.image()

        if let collapsedButton {
            collapsedRenderer.snapshot = snapshot
            collapsedButton.image = collapsedRenderer.image()
        }
    }

    /// Without a Dock icon (LSUIElement) the menu bar is the only way to quit.
    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "▊"
        item.button?.toolTip = "TouchStats"

        let menu = NSMenu()
        menu.addItem(
            withTitle: "Quit TouchStats", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"
        )
        item.menu = menu
        statusItem = item
    }

    // MARK: - Sampling

    private func tick() {
        let load = cpu.sample()
        snapshot.cpu = load
        snapshot.cpuHistory.append(load)
        if snapshot.cpuHistory.count > Self.historyLength {
            snapshot.cpuHistory.removeFirst(snapshot.cpuHistory.count - Self.historyLength)
        }

        snapshot.memory = MemorySampler.sample().usedFraction

        let throughput = network.sample()
        snapshot.down = throughput.down
        snapshot.up = throughput.up

        // The SMC is an I/O round trip per key; once every few seconds is plenty
        // for a sensor that moves this slowly.
        if ticks % 3 == 0 {
            snapshot.temperature = smc?.cpuTemperature()
            snapshot.fanRPM = smc?.fanSpeeds().max()
        }
        ticks += 1

        redraw()
    }

    private func refreshClaude() {
        claude.refresh()
        snapshot.claude = claude.usage
        redraw()
    }
}
