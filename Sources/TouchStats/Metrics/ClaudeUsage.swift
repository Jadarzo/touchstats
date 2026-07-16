import Foundation

struct ClaudeUsage {
    /// Spend inside the rolling windows the card meters against a budget.
    var fiveHourCost = 0.0
    var weekCost = 0.0
    var todayCost = 0.0

    var fiveHourTokens = 0
    var weekTokens = 0

    /// Display name of the most recently used model, e.g. "Opus 4.8".
    var model: String?
    /// True when a turn landed in the last few minutes — drives the status dot.
    var active = false

    /// Share of the plan's rolling limit already used, 0...1, as reported by
    /// Anthropic rather than priced locally. Nil whenever that number isn't
    /// available, and the meters fall back to `fiveHourCost` against a budget.
    var fiveHourLimit: Double?
    var weekLimit: Double?
}

/// Claude Code usage tallied from the JSONL transcripts the CLI writes under
/// ~/.claude/projects. The card needs *rolling* windows (last 5 hours, last 7
/// days), so each billable turn is retained as an entry and the windows are
/// re-summed on every refresh. Files are tailed from the last byte read, so a long
/// session isn't re-parsed each time.
///
/// Spend priced from a transcript is only ever an estimate. Claude Code knows the
/// real figure — its statusLine payload carries the plan's own limit percentages —
/// but that payload is pushed to a hook, never exposed for reading. So the true
/// numbers are used when a statusLine script has mirrored them to `stateFile`, and
/// the local estimate stands in when it hasn't.
final class ClaudeUsageSampler {
    private let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/projects")

    private let stateFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/statusline-state.json")

    private var offsets: [String: UInt64] = [:]
    private var entries: [Entry] = []
    private var seen: Set<String> = []
    private(set) var usage = ClaudeUsage()

    /// One billable assistant turn.
    private struct Entry {
        let time: Date
        let cost: Double
        let tokens: Int
        let model: String
        let requestID: String?
    }

    /// The widest window the card shows; entries older than this are dropped.
    private static let retention: TimeInterval = 7 * 24 * 3600
    private static let fiveHours: TimeInterval = 5 * 3600
    private static let activeWindow: TimeInterval = 5 * 60

    /// Per-million-token prices, keyed by a substring of the model id.
    /// Cache writes bill at 1.25x input; cache reads at 0.1x.
    private static let pricing: [(match: String, input: Double, output: Double)] = [
        ("opus", 15.0, 75.0),
        ("sonnet", 3.0, 15.0),
        ("haiku", 1.0, 5.0),
    ]

    func refresh() {
        guard let files = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil
        )?.compactMap({ $0 as? URL }).filter({ $0.pathExtension == "jsonl" }) else { return }

        for file in files {
            ingest(file)
        }

        prune()
        recompute()
        readPlanLimits()
    }

    // MARK: - Plan limits

    /// Overlay the real plan-limit percentages onto the recomputed estimate, when a
    /// statusLine script has left them behind. Runs after `recompute()`, which
    /// replaces `usage` wholesale.
    private func readPlanLimits() {
        guard let data = try? Data(contentsOf: stateFile),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }

        usage.fiveHourLimit = Self.limit(object["five_hour"])
        usage.weekLimit = Self.limit(object["seven_day"])
    }

    /// A window's used share, or nil once it has rolled over. Staleness is measured
    /// against `resets_at`, not against how long ago the file was written: the
    /// percentage doesn't decay while Claude Code is closed, it only stops meaning
    /// anything once the window it describes has reset.
    private static func limit(_ raw: Any?) -> Double? {
        guard let window = raw as? [String: Any],
              let percentage = window["used_percentage"] as? Double,
              let resetsAt = window["resets_at"] as? Double,
              Date().timeIntervalSince1970 < resetsAt
        else { return nil }
        return percentage / 100
    }

    private func ingest(_ file: URL) {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? handle.close() }

        let path = file.path
        let start = offsets[path] ?? 0

        // A transcript that shrank was rotated or replaced; re-read it from scratch.
        let size = (try? handle.seekToEnd()) ?? 0
        if size < start { offsets[path] = 0 }

        do {
            try handle.seek(toOffset: min(offsets[path] ?? 0, size))
        } catch {
            return
        }

        guard let data = try? handle.readToEnd(), !data.isEmpty else {
            offsets[path] = size
            return
        }

        // A refresh can land mid-line; rewind to the last newline so the partial
        // tail is re-read (and completed) next time around.
        guard let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) else { return }
        let complete = data[..<lastNewline]
        offsets[path] = (offsets[path] ?? 0) + UInt64(lastNewline) + 1

        for line in complete.split(separator: UInt8(ascii: "\n")) {
            accumulate(line: Data(line))
        }
    }

    private func accumulate(line: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let timestamp = object["timestamp"] as? String,
              let date = Self.isoParser.date(from: timestamp),
              Date().timeIntervalSince(date) <= Self.retention,
              let message = object["message"] as? [String: Any],
              let raw = message["usage"] as? [String: Any]
        else { return }

        // Retries and streaming resumes can emit the same assistant turn twice.
        let requestID = object["requestId"] as? String
        if let requestID {
            guard seen.insert(requestID).inserted else { return }
        }

        let input = raw["input_tokens"] as? Int ?? 0
        let output = raw["output_tokens"] as? Int ?? 0
        let cacheWrite = raw["cache_creation_input_tokens"] as? Int ?? 0
        let cacheRead = raw["cache_read_input_tokens"] as? Int ?? 0
        let tokens = input + output + cacheWrite + cacheRead

        let model = (message["model"] as? String ?? "").lowercased()
        var cost = 0.0
        if let price = Self.pricing.first(where: { model.contains($0.match) }) {
            let million = 1_000_000.0
            cost = Double(input) / million * price.input
                + Double(output) / million * price.output
                + Double(cacheWrite) / million * price.input * 1.25
                + Double(cacheRead) / million * price.input * 0.1
        }

        entries.append(
            Entry(time: date, cost: cost, tokens: tokens, model: model, requestID: requestID)
        )
    }

    /// Drop entries that have aged out of the widest window, and rebuild the dedup
    /// set from what survives so it can't grow without bound.
    private func prune() {
        let cutoff = Date().addingTimeInterval(-Self.retention)
        entries.removeAll { $0.time < cutoff }
        seen = Set(entries.compactMap { $0.requestID })
    }

    private func recompute() {
        let now = Date()
        let fiveHourStart = now.addingTimeInterval(-Self.fiveHours)
        let activeStart = now.addingTimeInterval(-Self.activeWindow)

        var fresh = ClaudeUsage()
        for entry in entries {
            fresh.weekCost += entry.cost
            fresh.weekTokens += entry.tokens
            if entry.time >= fiveHourStart {
                fresh.fiveHourCost += entry.cost
                fresh.fiveHourTokens += entry.tokens
            }
            if Calendar.current.isDateInToday(entry.time) {
                fresh.todayCost += entry.cost
            }
            if entry.time >= activeStart {
                fresh.active = true
            }
        }
        fresh.model = entries.max { $0.time < $1.time }.map { Self.displayModel($0.model) }
        usage = fresh
    }

    // MARK: - Model names

    /// Turn a raw model id ("claude-opus-4-8-2026...") into a card label ("Opus 4.8").
    private static func displayModel(_ raw: String) -> String {
        let id = raw.lowercased()
        let family: String
        if id.contains("opus") { family = "Opus" }
        else if id.contains("sonnet") { family = "Sonnet" }
        else if id.contains("haiku") { family = "Haiku" }
        else if id.contains("fable") { family = "Fable" }
        else { return "Claude" }

        // Pull a version like "4-8" or "3-5" and render it "4.8".
        if let range = id.range(of: #"\d+-\d+"#, options: .regularExpression) {
            return "\(family) \(id[range].replacingOccurrences(of: "-", with: "."))"
        }
        if let range = id.range(of: #"-(\d+)(?:-|$)"#, options: .regularExpression) {
            let digits = id[range].filter(\.isNumber)
            return "\(family) \(digits)"
        }
        return family
    }

    // MARK: - Dates

    private static let isoParser: ISO8601DateFormatter = {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return parser
    }()
}
