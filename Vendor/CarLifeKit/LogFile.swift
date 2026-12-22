// Append-only text log inside the app's Documents directory.
//
// A screenshot only shows the top of the list; a file can be pulled off the phone with
// `devicectl device copy from` and read in full, which is the only practical way to see a
// handshake that fails halfway.
//
// Retention is two days. New lines carry a full date; a file written by an older build is
// migrated on first use by anchoring its last line to the file modification date and walking
// backwards across midnight. The byte rotation below remains as a second bound for a single
// very noisy day.

import Foundation

final class CarLifeLogFile {
    private let url: URL
    private let queue = DispatchQueue(label: "carlife.logfile")
    private let limitBytes: Int
    /// How much of a rotated log is kept. A drive that filled the log must still leave the
    /// handshake that failed, so rotation trims the OLDEST bytes instead of deleting the file.
    private let retainedBytes: Int
    /// Lines older than this are removed. The default is the user-visible two-day policy.
    private let retention: TimeInterval
    private let now: () -> Date
    private var pending = Data()
    private var scheduled = false
    private var generation = 0
    private var lastPrune: Date?

    init(name: String = "xingge.log", directory: URL? = nil,
         limitBytes: Int = 1_500_000, retainedBytes: Int = 750_000,
         retention: TimeInterval = 2 * 24 * 60 * 60,
         now: @escaping () -> Date = Date.init) {
        precondition(retainedBytes > 0 && limitBytes >= retainedBytes)
        precondition(retention > 0)
        self.limitBytes = limitBytes
        self.retainedBytes = retainedBytes
        self.retention = retention
        self.now = now
        let base = directory
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        url = base.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // Migrate/prune before the first append. ProbeModel logs during launch, and appending a
        // dated line first would make a legacy file look mixed and lose its only date anchor.
        queue.sync { pruneLocked(force: true) }
    }

    var fileURL: URL { url }

    func append(_ line: String, urgent: Bool = false) {
        let data = Data((line + "\n").utf8)
        queue.async { [self] in
            pending.append(data)
            if urgent || pending.count >= 16_384 { flushBuffered(); return }
            guard !scheduled else { return }
            scheduled = true
            let ticket = generation
            queue.asyncAfter(deadline: .now() + 1) { [self] in
                guard generation == ticket else { return }
                flushBuffered()
            }
        }
    }

    /// The last `limit` lines, newest last. Used to restore the on-screen log after a relaunch.
    /// Reading the log is also a safe point to enforce the two-day retention.
    func tail(limit: Int = 300) -> [String] {
        queue.sync {
            flushBuffered(prune: false)
            pruneIfDueLocked()
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            return lines.count > limit ? Array(lines.suffix(limit)) : lines
        }
    }

    /// Discards every recorded line. Synchronous on purpose: a caller that clears the log and
    /// then writes a marker must not have the marker raced by a queued append from before the
    /// clear, and a cleared log must not reappear on the next relaunch restore.
    func reset() {
        queue.sync {
            pending.removeAll(); scheduled = false; generation += 1
            try? FileManager.default.removeItem(at: url)
            lastPrune = now()
        }
    }

    /// Waits until every queued append and reset has reached the file. Callers that must read
    /// their own writes back — a relaunch restore, or a test — need this ordering guarantee.
    func flush() {
        queue.sync {
            flushBuffered(prune: false)
            pruneLocked(force: true)
        }
    }

    private func flushBuffered(prune: Bool = true) {
        scheduled = false; generation += 1
        if !pending.isEmpty {
            let data = pending; pending = Data()
            Self.write(data, to: url, limitBytes: limitBytes, retainedBytes: retainedBytes)
        }
        if prune { pruneIfDueLocked() }
    }

    private func pruneIfDueLocked() {
        let current = now()
        if let last = lastPrune, current.timeIntervalSince(last) < 3600 { return }
        pruneLocked(force: true, current: current)
    }

    /// Removes lines older than `retention` and upgrades legacy `[HH:mm:ss]` prefixes to full
    /// dates. Runs on the serial queue, so it cannot race an append or a tail read.
    private func pruneLocked(force: Bool = false, current supplied: Date? = nil) {
        let current = supplied ?? now()
        if !force, let last = lastPrune, current.timeIntervalSince(last) < 3600 { return }
        lastPrune = current
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return }
        // Never rewrite bytes we cannot decode; a replacement character would corrupt evidence.
        guard let text = String(data: data, encoding: .utf8) else { return }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let anchor = (attributes?[.modificationDate] as? Date) ?? current
        let cutoff = current.addingTimeInterval(-retention)
        // Logs are chronological. If the first record is already dated and still inside the
        // retention window, there is nothing older to remove and no legacy prefix to migrate.
        let firstLine = text.prefix(while: { $0 != "\n" })
        if let first = Self.parse(String(firstLine)).date, first >= cutoff {
            return
        }
        let result = Self.prune(
            text: text,
            cutoff: cutoff,
            anchor: anchor
        )
        guard result.changed else { return }
        try? Data(result.text.utf8).write(to: url, options: .atomic)
    }

    /// Appends, then rotates by keeping the newest `retainedBytes` when the file exceeds
    /// `limitBytes`. A plain delete would discard the failing handshake the log exists to show.
    private static func write(_ data: Data, to url: URL, limitBytes: Int, retainedBytes: Int) {
        guard let handle = try? FileHandle(forWritingTo: url) else {
            try? data.write(to: url, options: .atomic)
            return
        }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
        guard let size = try? handle.offset(), size > UInt64(limitBytes) else { return }
        guard let all = try? Data(contentsOf: url), all.count > retainedBytes else { return }
        let kept = all.suffix(retainedBytes)
        // Start at a line boundary so the first kept line is not a partial record.
        let trimmed = kept.drop(while: { $0 != UInt8(ascii: "\n") }).dropFirst()
        try? handle.close()
        try? Data(trimmed).write(to: url, options: .atomic)
    }

    // MARK: - Retention

    private struct ParsedLine {
        var text: String
        var date: Date?
        var prefixLength: Int
        var time: DateComponents?
    }

    private struct PruneResult {
        var text: String
        var changed: Bool
        var dropped: Int
    }

    private static let calendar: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = .current
        return value
    }()

    private static let fullDateRegex = try! NSRegularExpression(
        pattern: "^\\[(\\d{4}-\\d{2}-\\d{2} \\d{2}:\\d{2}:\\d{2})\\]"
    )
    private static let timeOnlyRegex = try! NSRegularExpression(
        pattern: "^\\[(\\d{2}:\\d{2}:\\d{2})\\]"
    )

    private static func prune(text: String, cutoff: Date, anchor: Date) -> PruneResult {
        guard !text.isEmpty else { return PruneResult(text: text, changed: false, dropped: 0) }
        let trailingNewline = text.hasSuffix("\n")
        var lines = text.components(separatedBy: "\n")
        if trailingNewline, lines.last == "" { lines.removeLast() }
        var parsed = lines.map(parse)
        let hasFullDate = parsed.contains { $0.date != nil }

        // A legacy-only file whose last write predates the cutoff cannot contain a newer line:
        // every byte was written before that mtime. Delete the whole file without guessing dates.
        if !hasFullDate, anchor < cutoff {
            return PruneResult(text: "", changed: true, dropped: parsed.count)
        }

        // Legacy lines have no date. The last line is assumed to be from the file's
        // modification day; walking backwards, a time-of-day that jumps forward means the
        // previous line belongs to the previous day. This reconstructs a log that crossed
        // midnight and lets the two-day cutoff apply to it.
        var cursor: Date?
        for index in stride(from: parsed.count - 1, through: 0, by: -1) {
            if let date = parsed[index].date {
                cursor = date
                continue
            }
            if let time = parsed[index].time {
                let day = cursor ?? anchor
                var candidate = calendar.date(
                    bySettingHour: time.hour ?? 0,
                    minute: time.minute ?? 0,
                    second: time.second ?? 0,
                    of: day
                ) ?? day
                if candidate > day.addingTimeInterval(60) {
                    candidate = calendar.date(byAdding: .day, value: -1, to: candidate) ?? candidate
                }
                parsed[index].date = candidate
                cursor = candidate
            }
        }

        // A continuation line belongs to the timestamped record above it. Leading unknown
        // lines stay undated and are preserved rather than aged from mtime.
        var previous: Date?
        for index in parsed.indices {
            if let date = parsed[index].date {
                previous = date
            } else if let previous {
                parsed[index].date = previous
            }
        }

        var kept: [String] = []
        var dropped = 0
        for entry in parsed {
            if let date = entry.date, date < cutoff {
                dropped += 1
                continue
            }
            var line = entry.text
            if entry.time != nil, let date = entry.date {
                let suffix = line.dropFirst(entry.prefixLength)
                line = "[\(stamp(date))]" + suffix
            }
            kept.append(line)
        }

        var result = kept.joined(separator: "\n")
        if trailingNewline, !kept.isEmpty { result += "\n" }
        return PruneResult(text: result, changed: result != text, dropped: dropped)
    }

    private static func parse(_ line: String) -> ParsedLine {
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        if let match = fullDateRegex.firstMatch(in: line, range: range),
           let captured = Range(match.range(at: 1), in: line),
           let date = parseDate(String(line[captured])) {
            return ParsedLine(
                text: line,
                date: date,
                prefixLength: match.range(at: 0).length,
                time: nil
            )
        }
        if let match = timeOnlyRegex.firstMatch(in: line, range: range),
           let captured = Range(match.range(at: 1), in: line),
           let time = parseTime(String(line[captured])) {
            return ParsedLine(
                text: line,
                date: nil,
                prefixLength: match.range(at: 0).length,
                time: time
            )
        }
        return ParsedLine(text: line, date: nil, prefixLength: 0, time: nil)
    }

    private static func parseDate(_ value: String) -> Date? {
        let parts = value.split(separator: " ")
        guard parts.count == 2 else { return nil }
        let date = parts[0].split(separator: "-")
        let time = parts[1].split(separator: ":")
        guard date.count == 3, time.count == 3,
              let year = Int(date[0]), let month = Int(date[1]), let day = Int(date[2]),
              let hour = Int(time[0]), let minute = Int(time[1]), let second = Int(time[2])
        else { return nil }
        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        components.year = year; components.month = month; components.day = day
        components.hour = hour; components.minute = minute; components.second = second
        return calendar.date(from: components)
    }

    private static func parseTime(_ value: String) -> DateComponents? {
        let parts = value.split(separator: ":")
        guard parts.count == 3,
              let hour = Int(parts[0]), let minute = Int(parts[1]), let second = Int(parts[2]),
              (0..<24).contains(hour), (0..<60).contains(minute), (0..<60).contains(second)
        else { return nil }
        return DateComponents(hour: hour, minute: minute, second: second)
    }

    private static func stamp(_ date: Date) -> String {
        let parts = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: date
        )
        return String(
            format: "%04d-%02d-%02d %02d:%02d:%02d",
            parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
            parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0
        )
    }
}
