// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import UIKit

/// A paste-ready summary for a bug report: build, host, JIT readiness,
/// storage and the guest list with real on-disk sizes. Deliberately no
/// device identifier, account or file contents — only what deciding a
/// boot/switch/storage problem needs.
enum KernariumDiagnostics {
    struct Snapshot {
        var appVersion: String
        var build: String
        var systemVersion: String
        var deviceModel: String
        var debuggerAttached: Bool
        var activeFilename: String
        var runningFilename: String?
        var storageSummary: String
        var entries: [BootMenuEntry]
    }

    static func text(_ snapshot: Snapshot) -> String {
        var lines = [
            "Kernarium \(snapshot.appVersion) (\(snapshot.build))",
            "System: \(snapshot.systemVersion) · \(snapshot.deviceModel)",
            "JIT debugger attached: "
                + (snapshot.debuggerAttached ? "yes" : "no"),
            "Active guest: "
                + (snapshot.activeFilename.isEmpty
                    ? "(none)" : snapshot.activeFilename),
            "Running guest: " + (snapshot.runningFilename ?? "(none)"),
            "Storage: \(snapshot.storageSummary)",
            "Guests:",
        ]
        if snapshot.entries.isEmpty {
            lines.append("- (none)")
        } else {
            for entry in snapshot.entries.sorted(by: {
                $0.name.localizedStandardCompare($1.name)
                    == .orderedAscending
            }) {
                lines.append("- \(entry.name) · \(entry.detail)")
            }
        }
        return lines.joined(separator: "\n")
    }

    @MainActor
    static func current(
        activeFilename: String,
        runningFilename: String?,
        storageSummary: String,
        entries: [BootMenuEntry]
    ) -> String {
        let info = Bundle.main.infoDictionary
        return text(
            Snapshot(
                appVersion: info?["CFBundleShortVersionString"]
                    as? String ?? "?",
                build: info?["CFBundleVersion"] as? String ?? "?",
                systemVersion: UIDevice.current.systemName + " "
                    + UIDevice.current.systemVersion,
                deviceModel: UIDevice.current.model,
                debuggerAttached:
                    kernarium_runtime_loader_debugger_attached() != 0,
                activeFilename: activeFilename,
                runningFilename: runningFilename,
                storageSummary: storageSummary,
                entries: entries
            )
        )
    }
}
