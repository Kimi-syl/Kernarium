// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import Kernarium

struct KernariumLogTests {
    private func temporaryLog(
        maximumBytes: Int = KernariumLog.defaultMaximumBytes
    ) -> (KernariumLog, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "kernarium-log-tests-\(UUID().uuidString)",
                isDirectory: true
            )
        return (
            KernariumLog(
                directory: directory, maximumBytes: maximumBytes
            ),
            directory
        )
    }

    private func contents(_ directory: URL, _ name: String) -> String {
        let url = directory.appendingPathComponent(name)
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    @Test
    func recordsTimestampedEvents() {
        let (log, directory) = temporaryLog()
        log.record("booting debian.docker.tar")
        log.flush()
        let text = contents(directory, "kernarium.log")
        #expect(text.contains("[app] booting debian.docker.tar"))
        #expect(text.hasPrefix("[20"))
    }

    @Test
    func consoleOutputIsStrippedAndLineBuffered() {
        let (log, directory) = temporaryLog()
        log.recordConsole(
            Data("\u{1B}[1;32mKernel panic\u{1B}[0m: test\r\npartial".utf8)
        )
        log.flush()
        var text = contents(directory, "kernarium.log")
        #expect(text.contains("[guest] Kernel panic: test"))
        #expect(!text.contains("partial"))
        log.recordConsole(Data(" line\n".utf8))
        log.flush()
        text = contents(directory, "kernarium.log")
        #expect(text.contains("[guest] partial line"))
    }

    @Test
    func rotatesAtTheSizeCap() {
        let (log, directory) = temporaryLog(maximumBytes: 1_024)
        for index in 0..<40 {
            log.record("event \(index) " + String(repeating: "x", count: 40))
        }
        log.flush()
        #expect(
            !contents(directory, "kernarium.previous.log").isEmpty
        )
        #expect(log.sizeBytes <= 2 * 1_024 + 128)
        #expect(
            contents(directory, "kernarium.log").contains("event 39")
        )
    }

    @Test
    func exportCarriesDiagnosticsThenLogAndClearEmpties() throws {
        let (log, directory) = temporaryLog()
        log.record("runtime returned -3")
        let url = try log.makeExport(diagnostics: "Kernarium 1.0 (42)")
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.hasPrefix("Kernarium 1.0 (42)"))
        #expect(text.contains("--- Kernarium log ---"))
        #expect(text.contains("[app] runtime returned -3"))
        log.clear()
        #expect(log.sizeBytes == 0)
        #expect(contents(directory, "kernarium.log").isEmpty)
    }
}
