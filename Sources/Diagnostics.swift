import Foundation

// In-memory diagnostics for troubleshooting slow or unstable servers. Off by default,
// never written to disk, and never records credentials, query values or response bodies.
final class DiagnosticsStore: @unchecked Sendable {
    static let shared = DiagnosticsStore()

    struct Entry: Sendable {
        let id: UInt64
        let timestamp: Date
        let category: String
        let path: String
        let durationMs: Int?
        let status: Int?
        let note: String
    }

    private let lock = NSLock()
    private var enabled = false
    private var nextID: UInt64 = 0
    private var rolling: [Entry] = []
    private var anchors: [Entry] = []

    private let rollingLimit = 500
    private let anchorLimit = 50
    private let exportRollingLimit = 200
    private let exportByteLimit = 29_000
    private let hardByteLimit = 30_000
    private let lineLimit = 160
    // Bounded fields keep 550 entries well below the 300 KB memory budget.
    private let pathLimit = 72
    private let noteLimit = 96
    private let categoryLimit = 16

    var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }

    func setEnabled(_ value: Bool) {
        lock.lock()
        enabled = value
        lock.unlock()
    }

    func record(category: String, path: String = "", durationMs: Int? = nil,
                status: Int? = nil, note: String = "", anchor: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        guard enabled else { return }
        nextID &+= 1
        let entry = Entry(
            id: nextID,
            timestamp: Date(),
            category: clip(category, categoryLimit),
            path: clip(Self.sanitizePath(path), pathLimit),
            durationMs: durationMs,
            status: status,
            note: clip(note, noteLimit)
        )
        rolling.append(entry)
        if rolling.count > rollingLimit {
            rolling.removeFirst(rolling.count - rollingLimit)
        }
        if anchor {
            anchors.append(entry)
            if anchors.count > anchorLimit {
                anchors.removeFirst(anchors.count - anchorLimit)
            }
        }
    }

    func recordNetwork(path: String, started: Date, status: Int?, error: Error? = nil,
                       note: String = "") {
        let duration = max(0, Int(Date().timeIntervalSince(started) * 1000))
        let failedStatus = status.map { !(200..<300).contains($0) } ?? false
        let cancelled = error is CancellationError
            || (error as? URLError)?.code == .cancelled
        let message: String
        if let error {
            let detail = "\(error.localizedDescription) [\((error as NSError).domain) \((error as NSError).code)]"
            message = note.isEmpty ? detail : "\(note) \(detail)"
        } else {
            message = note
        }
        record(category: "network", path: path, durationMs: duration, status: status,
               note: message, anchor: failedStatus || (error != nil && !cancelled))
    }

    func recordDecode(path: String, error: Error, status: Int? = nil) {
        record(category: "decode", path: path, status: status,
               note: "decode failed: \(error.localizedDescription)", anchor: true)
    }

    // URL path only: host, query values, fragments and credentials never enter the log.
    static func sanitizePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let url = URL(string: trimmed), let scheme = url.scheme, !scheme.isEmpty {
            return url.path
        }
        if let cut = trimmed.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            return String(trimmed[..<cut])
        }
        return trimmed
    }

    // Export the newest 200 rolling entries plus all error anchors as one plain string
    // for the system share sheet; nothing is written to a file.
    func exportText() -> String {
        lock.lock()
        let recent = Array(rolling.suffix(exportRollingLimit))
        let errorAnchors = anchors
        lock.unlock()

        var lines: [String] = [clip("EVLog diagnostics | \(AppInfo.summary) | rolling=\(recent.count) errors=\(errorAnchors.count)", lineLimit)]
        if !errorAnchors.isEmpty {
            lines.append("--- errors (last \(errorAnchors.count)) ---")
            for entry in errorAnchors {
                lines.append(formatLine(entry))
            }
        }
        if !recent.isEmpty {
            var used = lines.joined(separator: "\n").utf8.count
            var keptReversed: [String] = []
            for entry in recent.reversed() {
                let line = formatLine(entry)
                let bytes = line.utf8.count + 1
                if used + bytes > exportByteLimit { break }
                keptReversed.append(line)
                used += bytes
            }
            if !keptReversed.isEmpty {
                lines.append("--- recent (last \(keptReversed.count) rolling) ---")
                lines.append(contentsOf: keptReversed.reversed())
            }
        }

        while lines.count > 1 && lines.joined(separator: "\n").utf8.count > hardByteLimit {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    private func formatLine(_ entry: Entry) -> String {
        let duration = entry.durationMs.map { "\($0)ms" } ?? "-"
        let status = entry.status.map { "\($0)" } ?? "-"
        let line = "\(Self.timestamp(entry.timestamp)) \(entry.category) \(entry.path) \(duration) \(status) \(entry.note)"
        return clip(line, lineLimit)
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm:ss.SSS"
        return formatter.string(from: date)
    }

    private func clip(_ value: String, _ limit: Int) -> String {
        let oneLine = value
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        return String(oneLine.prefix(max(0, limit)))
    }
}

enum AppInfo {
    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    static var commit: String {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "BuildCommit") as? String else {
            return "unknown"
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("$(") else { return "unknown" }
        return trimmed
    }

    static var summary: String {
        "EVLog \(version) · Commit \(commit)"
    }
}
