// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import Kernarium

struct DiagnosticsTests {
    @Test
    func diagnosticsSummariseGuestsWithoutIdentifiers() {
        let text = KernariumDiagnostics.text(
            .init(
                appVersion: "1.0",
                build: "42",
                systemVersion: "iOS 26.0",
                deviceModel: "iPad",
                debuggerAttached: false,
                activeFilename: "debian.docker.tar",
                runningFilename: nil,
                storageSummary: "1 GB on disk · 10 GB free",
                entries: [
                    BootMenuEntry(
                        name: "debian.docker.tar",
                        kind: .dockerArchive,
                        sizeBytes: 100,
                        allocatedSizeBytes: 100,
                        modified: nil
                    )
                ]
            )
        )
        #expect(text.contains("Kernarium 1.0 (42)"))
        #expect(text.contains("JIT debugger attached: no"))
        #expect(text.contains("debian.docker.tar · Docker archive"))
        #expect(text.contains("Running guest: (none)"))
    }
}
