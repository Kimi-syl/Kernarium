// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The debugging log: timestamped application events and the guest
/// serial console, appended to a rotating file in Documents/Logs so a
/// boot failure can be exported from the boot menu after the fact
/// instead of photographed off the screen. The console half is the
/// valuable part — it carries the kernel boot log and guest errors —
/// so it is captured whether or not the console surface exists, with
/// terminal escape sequences stripped. It can therefore contain
/// whatever the guest printed, including echoed commands; exporting
/// is always the user's explicit action.
final class KernariumLog: @unchecked Sendable {
    static let shared = KernariumLog(
        directory: RootfsImage.documentsDirectory
            .appendingPathComponent("Logs", isDirectory: true)
    )

    /// One file this large, plus the previous one, bounds the log at
    /// about 4 MiB however long the guest streams console output.
    static let defaultMaximumBytes = 2 * 1_024 * 1_024
    /// An export keeps at most this much of the newest log, so the
    /// shared file stays attachable to a bug report.
    static let exportMaximumLogBytes = 1_500_000

    private let directory: URL
    private let maximumBytes: Int
    private let queue = DispatchQueue(
        label: "KernariumLog", qos: .utility
    )
    private let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [
            .withInternetDateTime, .withFractionalSeconds,
        ]
        return formatter
    }()

    // Touched only on `queue`.
    private var currentBytes: Int
    private var consolePartialLine = ""

    private var currentURL: URL {
        directory.appendingPathComponent("kernarium.log")
    }
    private var previousURL: URL {
        directory.appendingPathComponent("kernarium.previous.log")
    }

    init(
        directory: URL,
        maximumBytes: Int = KernariumLog.defaultMaximumBytes
    ) {
        self.directory = directory
        self.maximumBytes = max(1_024, maximumBytes)
        let attributes = try? FileManager.default.attributesOfItem(
            atPath: directory.appendingPathComponent("kernarium.log").path
        )
        currentBytes = (attributes?[.size] as? NSNumber)?.intValue ?? 0
    }

    /// Records one application event, mirrored to the console the
    /// existing `print` call sites already reach.
    func record(_ message: String, category: String = "app") {
        print("Kernarium: \(message)")
        let line = "[\(timestampFormatter.string(from: Date()))] "
            + "[\(category)] \(message)\n"
        queue.async { self.append(line) }
    }

    /// Records guest serial output. Complete lines are written as
    /// they arrive; a trailing partial line is held until its
    /// newline, so a prompt without one is not split across entries.
    func recordConsole(_ data: Data) {
        guard !data.isEmpty else { return }
        queue.async {
            self.consolePartialLine += Self.plainText(data)
            while let newline = self.consolePartialLine
                .firstIndex(of: "\n")
            {
                let line = String(
                    self.consolePartialLine[..<newline]
                )
                self.consolePartialLine = String(
                    self.consolePartialLine[
                        self.consolePartialLine.index(after: newline)...
                    ]
                )
                if !line.isEmpty {
                    self.append("[guest] \(line)\n")
                }
            }
            // A guest streaming without newlines must not grow the
            // held line without bound.
            if self.consolePartialLine.count > 8_192 {
                self.append("[guest] \(self.consolePartialLine)\n")
                self.consolePartialLine = ""
            }
        }
    }

    /// Waits for queued writes; export and tests need the file to
    /// hold everything recorded so far.
    func flush() {
        queue.sync {}
    }

    var sizeBytes: Int64 {
        flush()
        return [currentURL, previousURL].reduce(Int64(0)) { total, url in
            let attributes = try? FileManager.default.attributesOfItem(
                atPath: url.path
            )
            return total
                + Int64((attributes?[.size] as? NSNumber)?.intValue ?? 0)
        }
    }

    func clear() {
        queue.sync {
            consolePartialLine = ""
            currentBytes = 0
            try? FileManager.default.removeItem(at: currentURL)
            try? FileManager.default.removeItem(at: previousURL)
        }
    }

    /// Writes a shareable export: the diagnostics summary first, then
    /// the newest log tail, previous file before current.
    func makeExport(diagnostics: String) throws -> URL {
        flush()
        var log = Data()
        for url in [previousURL, currentURL] {
            if let data = try? Data(contentsOf: url) {
                log.append(data)
            }
        }
        if log.count > Self.exportMaximumLogBytes {
            log = log.suffix(Self.exportMaximumLogBytes)
            // Start at a line boundary, not mid-line.
            if let newline = log.firstIndex(of: UInt8(ascii: "\n")) {
                log = log[log.index(after: newline)...]
            }
        }
        let stampFormatter = DateFormatter()
        stampFormatter.locale = Locale(identifier: "en_US_POSIX")
        stampFormatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = directory.appendingPathComponent(
            "kernarium-log-\(stampFormatter.string(from: Date())).txt"
        )
        var export = Data(
            (diagnostics + "\n\n--- Kernarium log ---\n").utf8
        )
        if log.isEmpty {
            export.append(Data("(log is empty)\n".utf8))
        } else {
            export.append(log)
        }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        try export.write(to: url, options: .atomic)
        return url
    }

    // MARK: - Writing (queue only)

    private func append(_ line: String) {
        let data = Data(line.utf8)
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
            if currentBytes > 0,
                currentBytes + data.count > maximumBytes
            {
                try? FileManager.default.removeItem(at: previousURL)
                try FileManager.default.moveItem(
                    at: currentURL, to: previousURL
                )
                currentBytes = 0
            }
            if !FileManager.default.fileExists(atPath: currentURL.path) {
                FileManager.default.createFile(
                    atPath: currentURL.path, contents: nil
                )
            }
            let handle = try FileHandle(forWritingTo: currentURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            currentBytes += data.count
        } catch {
            // Logging must never take the guest down with it; the
            // console mirror in `record` is the fallback.
        }
    }

    /// Guest output as plain text: CSI/OSC escape sequences and
    /// control characters removed, tab and newline kept, carriage
    /// returns dropped so progress lines do not duplicate.
    static func plainText(_ data: Data) -> String {
        let text = String(decoding: data, as: UTF8.self)
        var result = ""
        result.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character == "\u{1B}" {
                index = skipEscapeSequence(in: text, from: index)
                continue
            }
            if character == "\n" || character == "\t"
                || !character.isControl
            {
                result.append(character)
            }
            index = text.index(after: index)
        }
        return result
    }

    /// The index just past the escape sequence starting at `start`
    /// (which holds ESC), or the end of the string when the sequence
    /// is cut off by the chunk boundary.
    private static func skipEscapeSequence(
        in text: String, from start: String.Index
    ) -> String.Index {
        var index = text.index(after: start)
        guard index < text.endIndex else { return index }
        switch text[index] {
        case "[":
            // CSI: parameters/intermediates until a final byte.
            index = text.index(after: index)
            while index < text.endIndex,
                let scalar = text[index].unicodeScalars.first,
                !(0x40...0x7E).contains(scalar.value)
            {
                index = text.index(after: index)
            }
            return index < text.endIndex
                ? text.index(after: index) : index
        case "]":
            // OSC: until BEL or ESC backslash.
            index = text.index(after: index)
            while index < text.endIndex {
                if text[index] == "\u{07}" {
                    return text.index(after: index)
                }
                if text[index] == "\u{1B}" {
                    let next = text.index(after: index)
                    return next < text.endIndex
                        ? text.index(after: next) : next
                }
                index = text.index(after: index)
            }
            return index
        default:
            // A two-character sequence.
            return text.index(after: index)
        }
    }
}

private extension Character {
    var isControl: Bool {
        unicodeScalars.allSatisfy {
            CharacterSet.controlCharacters.contains($0)
        }
    }
}
