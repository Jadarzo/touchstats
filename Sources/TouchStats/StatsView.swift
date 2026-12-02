import AppKit

/// One refresh cycle's worth of numbers, handed to the view to draw.
struct Snapshot {
    var cpu = 0.0            // 0...1
    var cpuHistory: [Double] = []
    var memory = 0.0         // 0...1
    var down = 0.0           // bytes/sec
    var up = 0.0             // bytes/sec
    var temperature: Double? // °C
    var fanRPM: Double?
    var claude = ClaudeUsage()
}

/// Renders the widget strip: five cells in a row. CPU, RAM and temperature each
/// show a neon progress bar under their value; network and Claude spend stay as
/// two-line text. Everything is hand-drawn into a 30pt-tall NSImage — the strip is
/// too short for stacked AppKit controls, and a live NSView lays out at zero width
/// in the tray.
///
/// The `compact` flag swaps the five-cell row for a single collapsed CPU glyph,
/// used as the Control Strip representation that taps open into the full strip.
final class StatsRenderer {
    var snapshot = Snapshot()

    var compact = false {
        didSet { cachedWidth = nil }
    }

    private struct Cell {
        let metric: Int
        let caption: String?
        let width: CGFloat
    }

    private static let fullCells: [Cell] = [
        Cell(metric: 0, caption: "CPU", width: 60),
        Cell(metric: 1, caption: "RAM", width: 60),
        Cell(metric: 2, caption: nil, width: 92),
        Cell(metric: 3, caption: "TMP · FAN", width: 104),
        Cell(metric: 4, caption: nil, width: 202),
    ]

    private static let claudeNameBlock: CGFloat = 68

    /// Dollar budgets the Claude meters fall back to when the plan's own limits
    /// aren't available, overridable from the env.
    private static let fiveHourBudget = envDouble("TOUCHSTATS_BUDGET_5H", default: 30.0)
    private static let weekBudget = envDouble("TOUCHSTATS_BUDGET_WK", default: 300.0)

    private static let compactCells: [Cell] = [
        Cell(metric: 0, caption: "CPU", width: 52),
    ]

    private var cells: [Cell] { compact ? Self.compactCells : Self.fullCells }

    private var cachedWidth: CGFloat?

    var totalWidth: CGFloat {
        if let cachedWidth { return cachedWidth }
        let width = cells.reduce(0) { $0 + $1.width }
            + CGFloat(cells.count - 1) * Self.gap + 2 * Self.margin
        cachedWidth = width
        return width
    }

    private static let gap: CGFloat = 9
    private static let margin: CGFloat = 6
    static let height: CGFloat = 30

    func image() -> NSImage {
        let size = NSSize(width: totalWidth, height: Self.height)
        let image = NSImage(size: size, flipped: false) { [self] bounds in
            render(in: bounds)
            return true
        }
        // Template images get flattened to a monochrome mask, which would throw
        // away every colour the bars and thresholds encode.
        image.isTemplate = false
        return image
    }

    private func render(in bounds: NSRect) {
        var x = Self.margin
        for (index, cell) in cells.enumerated() {
            let frame = NSRect(x: x, y: 0, width: cell.width, height: bounds.height)
            draw(cell: cell.metric, caption: cell.caption, in: frame)
            x += cell.width + Self.gap

            if index < cells.count - 1 {
                let divider = NSRect(x: x - Self.gap / 2 - 0.5, y: 7, width: 1, height: 16)
                NSColor.white.withAlphaComponent(0.14).setFill()
                divider.fill()
            }
        }
    }

    private func draw(cell index: Int, caption: String?, in frame: NSRect) {
        switch index {
        case 0:
            drawBarCell(caption, value: Self.percent(snapshot.cpu), fraction: snapshot.cpu,
                        color: Self.loadColor(snapshot.cpu), valueSize: 12, in: frame)
        case 1:
            drawBarCell(caption, value: Self.percent(snapshot.memory), fraction: snapshot.memory,
                        color: Self.loadColor(snapshot.memory), valueSize: 12, in: frame)
        case 2:
            if let caption { drawCaption(caption, in: frame) }
            drawValue(
                "↓\(Self.rate(snapshot.down))\n↑\(Self.rate(snapshot.up))",
                in: frame, color: .white, size: 11, lines: 2
            )
        case 3:
            drawBarCell(caption, value: thermal(), fraction: temperatureFraction(),
                        color: temperatureColor(), valueSize: 11, in: frame)
        case 4:
            if compact { break }
            drawClaudeCard(in: frame)
        default:
            break
        }
    }

    // MARK: - Claude card

    /// App badge · name · status dot · model pill · 5h/Wk usage meters.
    private func drawClaudeCard(in frame: NSRect) {
        let usage = snapshot.claude
        var x = frame.minX + 2

        let iconSize: CGFloat = 22
        let iconRect = NSRect(
            x: x, y: (frame.height - iconSize) / 2, width: iconSize, height: iconSize
        )
        fill(iconRect, radius: 6, color: Self.claudeColor)
        drawCentered("CL", in: iconRect, font: .systemFont(ofSize: 10, weight: .heavy), color: .white)
        x = iconRect.maxX + 7

        let nameFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        "Claude".draw(at: NSPoint(x: x, y: 15), withAttributes: [.font: nameFont, .foregroundColor: NSColor.white])
        let nameWidth = "Claude".size(withAttributes: [.font: nameFont]).width

        let dotColor = usage.active ? Self.green : NSColor.white.withAlphaComponent(0.25)
        let dot = NSRect(x: x + nameWidth + 5, y: 20, width: 5, height: 5)
        drawGlowing(dotColor) { dotColor.setFill(); NSBezierPath(ovalIn: dot).fill() }

        let model = usage.model ?? "Claude"
        let pillFont = NSFont.systemFont(ofSize: 8.5, weight: .semibold)
        let pillTextWidth = model.size(withAttributes: [.font: pillFont]).width
        let pill = NSRect(x: x, y: 2, width: pillTextWidth + 10, height: 12)
        stroke(pill, radius: 4, color: NSColor.white.withAlphaComponent(0.22), width: 0.75)
        drawCentered(model, in: pill, font: pillFont, color: NSColor.white.withAlphaComponent(0.7))

        x += Self.claudeNameBlock + 10
        let meterWidth = frame.maxX - 2 - x
        drawMeter("5h", fraction: usage.fiveHourLimit ?? Self.spend(usage.fiveHourCost, of: Self.fiveHourBudget),
                  in: NSRect(x: x, y: 15, width: meterWidth, height: 12))
        drawMeter("Wk", fraction: usage.weekLimit ?? Self.spend(usage.weekCost, of: Self.weekBudget),
                  in: NSRect(x: x, y: 3, width: meterWidth, height: 12))
    }

    private static func spend(_ cost: Double, of budget: Double) -> Double {
        budget > 0 ? cost / budget : 0
    }

    private func drawMeter(_ label: String, fraction raw: Double, in frame: NSRect) {
        let color = Self.loadColor(raw)

        label.draw(
            at: NSPoint(x: frame.minX, y: frame.minY + 1),
            withAttributes: [
                .font: NSFont.systemFont(ofSize: 8, weight: .semibold),
                .foregroundColor: NSColor.white.withAlphaComponent(0.5),
            ]
        )

        let labelWidth: CGFloat = 16
        let percentWidth: CGFloat = 30
        let track = NSRect(
            x: frame.minX + labelWidth, y: frame.midY - 1.5,
            width: frame.width - labelWidth - percentWidth, height: 3
        )
        fill(track, radius: 1.5, color: NSColor.white.withAlphaComponent(0.13))
        if raw > 0 {
            let filled = NSRect(
                x: track.minX, y: track.minY,
                width: max(3, track.width * CGFloat(min(raw, 1))), height: track.height
            )
            drawGlowing(color) { fill(filled, radius: 1.5, color: color) }
        }

        let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold)
        let text = "\(Int((raw * 100).rounded()))%"
        let width = text.size(withAttributes: [.font: font]).width
        text.draw(
            at: NSPoint(x: frame.maxX - width, y: frame.minY + 0.5),
            withAttributes: [.font: font, .foregroundColor: color]
        )
    }

    // MARK: - Cell drawing

    /// Caption on top, value in the middle, a progress bar along the bottom.
    private func drawBarCell(
        _ caption: String?, value: String, fraction: Double, color: NSColor,
        valueSize: CGFloat, in frame: NSRect
    ) {
        if let caption { drawCaption(caption, in: frame) }

        let font = NSFont.monospacedDigitSystemFont(ofSize: valueSize, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = value.size(withAttributes: attributes)
        value.draw(
            at: NSPoint(x: frame.midX - size.width / 2, y: 6),
            withAttributes: attributes
        )

        let track = NSRect(x: frame.minX + 5, y: 2, width: frame.width - 10, height: 3)
        fill(track, radius: 1.5, color: NSColor.white.withAlphaComponent(0.13))
        if fraction > 0 {
            let filled = NSRect(
                x: track.minX, y: track.minY,
                width: max(3, track.width * CGFloat(min(fraction, 1))), height: track.height
            )
            drawGlowing(color) { fill(filled, radius: 1.5, color: color) }
        }
    }

    private func drawCaption(_ text: String, in frame: NSRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 8, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.45),
            .kern: 0.5,
        ]
        let size = text.size(withAttributes: attributes)
        text.draw(
            at: NSPoint(x: frame.midX - size.width / 2, y: frame.maxY - 9),
            withAttributes: attributes
        )
    }

    private func drawValue(
        _ text: String, in frame: NSRect, color: NSColor,
        size fontSize: CGFloat = 16, lines: Int = 1
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 0
        paragraph.maximumLineHeight = fontSize + 1

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]

        let height = (fontSize + 3) * CGFloat(lines)
        let y = (Self.height - height) / 2
        let box = NSRect(x: frame.minX, y: y, width: frame.width, height: height)
        text.draw(in: box, withAttributes: attributes)
    }

    // MARK: - Primitives

    private func fill(_ rect: NSRect, radius: CGFloat, color: NSColor) {
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }

    /// Runs `body` with a soft same-colour shadow so fills read as neon.
    private func drawGlowing(_ color: NSColor, _ body: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        let glow = NSShadow()
        glow.shadowColor = color.withAlphaComponent(0.9)
        glow.shadowBlurRadius = 3
        glow.shadowOffset = .zero
        glow.set()
        body()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func stroke(_ rect: NSRect, radius: CGFloat, color: NSColor, width: CGFloat) {
        let path = NSBezierPath(
            roundedRect: rect.insetBy(dx: width / 2, dy: width / 2),
            xRadius: radius, yRadius: radius
        )
        color.setStroke()
        path.lineWidth = width
        path.stroke()
    }

    private func drawCentered(_ text: String, in rect: NSRect, font: NSFont, color: NSColor) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = text.size(withAttributes: attributes)
        text.draw(
            at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
            withAttributes: attributes
        )
    }

    // MARK: - Formatting

    private static func percent(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    private static func rate(_ bytesPerSecond: Double) -> String {
        let units: [(threshold: Double, suffix: String)] = [
            (1_000_000_000, "G"), (1_000_000, "M"), (1_000, "K"),
        ]
        for unit in units where bytesPerSecond >= unit.threshold {
            let scaled = bytesPerSecond / unit.threshold
            return scaled < 10
                ? String(format: "%.1f%@", scaled, unit.suffix)
                : String(format: "%.0f%@", scaled, unit.suffix)
        }
        return "0"
    }

    /// "44° 2400 rpm", or "44° fan off" while the fan is stopped. The fan is shown
    /// even when no temperature sensor reads.
    private func thermal() -> String {
        let degrees = snapshot.temperature.map { "\(Int($0.rounded()))°" } ?? "—"
        guard let rpm = snapshot.fanRPM else { return degrees }
        return rpm < 1 ? "\(degrees) fan off" : "\(degrees) \(Int(rpm.rounded())) rpm"
    }

    // MARK: - Colors

    private static let claudeColor = NSColor(red: 0.85, green: 0.47, blue: 0.31, alpha: 1)
    private static let green = NSColor(red: 0.33, green: 0.94, blue: 0.55, alpha: 1)

    private static func envDouble(_ key: String, default fallback: Double) -> Double {
        Double(ProcessInfo.processInfo.environment[key] ?? "") ?? fallback
    }

    private static func loadColor(_ value: Double) -> NSColor {
        switch value {
        case ..<0.5: return NSColor(red: 0.33, green: 0.94, blue: 0.55, alpha: 1)
        case ..<0.8: return NSColor(red: 0.98, green: 0.79, blue: 0.35, alpha: 1)
        default: return NSColor(red: 0.97, green: 0.45, blue: 0.42, alpha: 1)
        }
    }

    /// Idles around 45°C, throttles near 90°C.
    private func temperatureFraction() -> Double {
        guard let temperature = snapshot.temperature else { return 0 }
        return max(0, (temperature - 45) / 45)
    }

    private func temperatureColor() -> NSColor {
        snapshot.temperature == nil ? .white : Self.loadColor(temperatureFraction())
    }
}
