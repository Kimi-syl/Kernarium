// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GuestHostCore
import Testing
@testable import Kernarium

/// Kernarium's one display switch is two of the scales the shared display
/// takes: Retina mode is the screen's own pixels, and its absence is one guest
/// pixel to a point.
@MainActor
struct DisplayScaleTests {
    private func launcher(retinaMode: Bool) -> EmulatorLauncher {
        EmulatorLauncher(
            configuration: EmulatorConfiguration(
                vCPUCount: 2, guestMemoryMiB: 1536, overlaySizeGiB: 8, androidDiskSizeGiB: 8,
                rootfsFilename: "x.erofs", retinaMode: retinaMode, autoResizeGuest: true, androidBootMode: .automatic
            ))
    }

    @Test func retinaModeIsNativeAndTheOtherIsPoints() {
        #expect(launcher(retinaMode: true).displayScale == .native)
        #expect(launcher(retinaMode: false).displayScale == .points)
    }

    @Test func theSwitchKeepsItsLayout() throws {
        let points = CGSize(width: 390, height: 700)
        let native = try #require(
            GuestDisplayLayout(
                scale: launcher(retinaMode: true).displayScale, points: points, nativeScale: 3))
        #expect((native.width, native.height, native.dotsPerInch) == (1170, 2100, 480))
        let off = try #require(
            GuestDisplayLayout(
                scale: launcher(retinaMode: false).displayScale, points: points, nativeScale: 3))
        #expect((off.width, off.height, off.dotsPerInch) == (390, 700, 160))
    }
}

@MainActor
struct GamingPresetTests {
    @Test func presetFavoursGpuHeadroom() {
        var configuration = EmulatorConfiguration(
            vCPUCount: 8, guestMemoryMiB: 4096, overlaySizeGiB: 8,
            androidDiskSizeGiB: 8, rootfsFilename: "x.erofs",
            retinaMode: true, autoResizeGuest: false,
            androidBootMode: .automatic)
        configuration.applyGamingPreset(
            maximumVCPUCount: 8,
            bound: { _ in 4096 },
            defaultGuestMemory: { _ in 3072 })
        #expect(configuration.retinaMode == false)
        #expect(configuration.autoResizeGuest == true)
        #expect(configuration.vCPUCount == 4)
        #expect(configuration.guestMemoryMiB == 3072)
    }
}
