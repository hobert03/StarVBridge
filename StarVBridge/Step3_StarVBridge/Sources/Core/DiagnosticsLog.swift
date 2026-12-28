import Foundation
import os

struct DiagLogEntry: Identifiable, Sendable {
    let id: UInt64
    let timestamp: String
    let category: String
    let level: Level
    let message: String

    enum Level: String, Sendable {
        case info = "INFO"
        case warn = "WARN"
        case error = "ERR"
    }
}

/// Thread-safe, RT-safe (via async dispatch) ring-buffer diagnostic logger with optional file export.
final class DiagnosticsLog: @unchecked Sendable {
    static let shared = DiagnosticsLog()

    private var lock = os_unfair_lock_s()
    private var entries: [DiagLogEntry] = []
    private var nextID: UInt64 = 1
    private let maxEntries = 300
    private let fileQueue = DispatchQueue(label: "com.starv.starvbridge.diaglog", qos: .utility)
    private let timeFormatter: DateFormatter

    private init() {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        self.timeFormatter = df
    }

    func log(_ category: String, _ message: String, level: DiagLogEntry.Level = .info) {
        let now = Date()
        fileQueue.async { [weak self] in
            guard let self = self else { return }
            let ts = self.timeFormatter.string(from: now)
            os_unfair_lock_lock(&self.lock)
            let entry = DiagLogEntry(id: self.nextID, timestamp: ts, category: category, level: level, message: message)
            self.nextID &+= 1
            self.entries.append(entry)
            if self.entries.count > self.maxEntries {
                self.entries.removeFirst(self.entries.count - self.maxEntries)
            }
            os_unfair_lock_unlock(&self.lock)

            let line = "[\(ts)] [\(level.rawValue)] [\(category)] \(message)"
            print(line)
            self.appendToDisk(line + "\n")
        }
    }

    func snapshot(limit: Int = 120) -> [DiagLogEntry] {
        os_unfair_lock_lock(&lock)
        let tail = entries.suffix(limit)
        os_unfair_lock_unlock(&lock)
        return Array(tail)
    }

    func exportText() -> String {
        os_unfair_lock_lock(&lock)
        let copy = entries
        os_unfair_lock_unlock(&lock)
        return copy.map { "[\($0.timestamp)] [\($0.level.rawValue)] [\($0.category)] \($0.message)" }.joined(separator: "\n")
    }

    func clear() {
        os_unfair_lock_lock(&lock)
        entries.removeAll(keepingCapacity: true)
        os_unfair_lock_unlock(&lock)
    }

    private func appendToDisk(_ line: String) {
        let url = URL(fileURLWithPath: "/tmp/starvbridge_diag.log")
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? UInt64, size > 2_000_000 {
                try? data.write(to: url, options: .atomic)
                return
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            }
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}
