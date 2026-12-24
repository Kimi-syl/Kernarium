// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

enum AndroidBootMode: UInt32, CaseIterable, Identifiable {
    static let environmentKey = "KERNARIUM_ANDROID_BOOT_MODE"

    case automatic = 0
    case normal = 1
    case recovery = 2

    var id: UInt32 { rawValue }

    var title: String {
        switch self {
        case .automatic:
            "Automatic"
        case .normal:
            "Normal"
        case .recovery:
            "Recovery"
        }
    }

    init?(environmentValue: String) {
        switch environmentValue {
        case "auto": self = .automatic
        case "normal": self = .normal
        case "recovery": self = .recovery
        default: return nil
        }
    }
}

struct EmulatorConfiguration: Equatable {
    static let vCPUEnvironmentKey = "KERNARIUM_VCPU_COUNT"
    static let guestMemoryEnvironmentKey = "KERNARIUM_GUEST_MEMORY_MIB"
    static let overlaySizeEnvironmentKey = "KERNARIUM_OVERLAY_SIZE_GIB"
    static let androidDiskSizeEnvironmentKey = "KERNARIUM_ANDROID_DISK_SIZE_GIB"
    static let retinaEnvironmentKey = "KERNARIUM_RETINA_MODE"
    static let autoResizeGuestEnvironmentKey = "KERNARIUM_GPU_AUTO_RESIZE"
    // The three launch parameters of the host GPU's fixed budget
    // B = max(L - A - G - E - S, 352 MiB): A, the application's own
    // expected ceiling; E_rest, the guest side's memory beyond the gadget
    // cache; and S, the headroom left unused. Only the environment states
    // them, for a measurement run.
    static let gpuBudgetApplicationEnvironmentKey =
        "KERNARIUM_GPU_BUDGET_APP_MIB"
    static let gpuBudgetEngineEnvironmentKey =
        "KERNARIUM_GPU_BUDGET_ENGINE_MIB"
    static let gpuBudgetHeadroomEnvironmentKey =
        "KERNARIUM_GPU_BUDGET_HEADROOM_MIB"
    // They default to the conservative launch set of
    // runtime/guest_memory_budget.hpp, which the loader answers without a
    // runtime: the set the default guest RAM is measured with, so the budget a
    // launch gets is the one that default leaves.
    private static let launchMemorySet =
        kernarium_runtime_loader_launch_memory_set()
    // The set the most guest RAM the settings offer is measured with: it
    // counts none of A, E_rest and S, whatever a launch states for them.
    private static let maximumMemorySet =
        kernarium_runtime_loader_maximum_memory_set()
    static var defaultGPUBudgetApplicationMiB: Int {
        Int(launchMemorySet.application_mib)
    }
    static var defaultGPUBudgetEngineMiB: Int {
        Int(launchMemorySet.engine_mib)
    }
    static var defaultGPUBudgetHeadroomMiB: Int {
        Int(launchMemorySet.headroom_mib)
    }
    static let gpuBudgetParameterRangeMiB = 0...16384
    // The sizes the stepper steps through: from 512 MiB in 64 MiB steps, through
    // the top of any range, 1 TiB (`guest_memory_range_maximum_mib`), which is
    // the shape of the runtime's own test (`guest_memory_admitted`); the hosted
    // tests hold these figures to the loader's answers. The most it offers at
    // a vCPU count is the runtime's budget answer (`systemGuestMemoryBound`),
    // which the host's ceiling bounds, and every size it offers is one the
    // runtime starts.
    static let guestMemoryRangeMiB = 512...(1 << 20)
    static let guestMemoryStepMiB = 64
    /// The most guest RAM this host admits whatever the memory limit says: the
    /// window the runtime puts the kernel in and the host's RAM, as the loader
    /// answers. The settings' note about the limit shows below it.
    static let guestMemoryCeilingMiB =
        Int(kernarium_runtime_loader_guest_memory_ceiling_mib())
    static let overlaySizeRangeGiB = 1...32
    // The release's data disk template allows 4 through 64 GiB; the setting
    // keeps its established floor.
    static let androidDiskSizeRangeGiB = 6...64
    /// The guest RAM a new configuration takes at `vCPUCount` vCPUs, as the
    /// runtime's own rule gives it, read through the loader against the memory
    /// limit the system sets this process: the most the conservative launch
    /// set leaves the host GPU its floor for, in half-gibibyte steps from
    /// 1536 MiB, held to 4096 and never above the maximum the settings offer.
    /// A device takes less than a Mac, which sets no limit and has 4096. A
    /// value the user stored is kept.
    typealias DefaultGuestMemory = (_ vCPUCount: Int) -> Int

    static let systemDefaultGuestMemory: DefaultGuestMemory = { vCPUCount in
        Int(
            kernarium_runtime_loader_default_guest_memory_mib(
                UInt32(clamping: max(vCPUCount, 1)),
                launchMemorySet
            ))
    }
    static let defaultOverlaySizeGiB = 8
    static let consoleFontSizeRange = 8...24
    static let defaultConsoleFontSize = 12

    /// The serial console's font size as stored, for the console's own
    /// configuration, which is built before any configuration is loaded.
    static var consoleFontSize: Int {
        let stored = UserDefaults.standard.integer(forKey: Key.consoleFontSize)
        return stored == 0
            ? defaultConsoleFontSize
            : min(max(stored, consoleFontSizeRange.lowerBound), consoleFontSizeRange.upperBound)
    }
    static let defaultAndroidDiskSizeGiB = 8
    static let defaultRetinaMode = false
    static let defaultAutoResizeGuest = true
    static let defaultAndroidBootMode = AndroidBootMode.automatic

    var vCPUCount: Int
    var guestMemoryMiB: Int
    var overlaySizeGiB: Int
    var androidDiskSizeGiB: Int
    var rootfsFilename: String
    var retinaMode: Bool
    var autoResizeGuest: Bool
    var androidBootMode: AndroidBootMode
    /// Boot the remembered guest at launch instead of showing the boot menu.
    var autoBootLast = false
    var consoleFontSize = Self.defaultConsoleFontSize
    var gpuBudgetApplicationMiB = defaultGPUBudgetApplicationMiB
    var gpuBudgetEngineMiB = defaultGPUBudgetEngineMiB
    var gpuBudgetHeadroomMiB = defaultGPUBudgetHeadroomMiB

    /// The most guest RAM, in MiB, for a vCPU count.
    typealias GuestMemoryBound = (_ vCPUCount: Int) -> Int

    /// What the system allows: the runtime's own budget formula with the
    /// maximum set, read through the loader against the memory limit the
    /// system sets this process, the host's ceiling where it sets none (a
    /// Mac).
    static let systemGuestMemoryBound: GuestMemoryBound = { vCPUCount in
        Int(
            kernarium_runtime_loader_maximum_guest_memory_mib(
                UInt32(clamping: max(vCPUCount, 1)),
                maximumMemorySet
            ))
    }

    /// The most guest RAM the settings offer at `vCPUCount` vCPUs: a size of
    /// the stepper's range that leaves the host GPU its floor under the
    /// memory limit. Each added vCPU holds more of the process's memory, so
    /// the bound falls as the count rises. Zero where the runtime says no size
    /// fits (the process has no room for the window of even the smallest
    /// guest): nothing is offered, and a start is refused (`MemoryRefusal`).
    func maximumGuestMemoryMiB(
        vCPUCount: Int,
        bound: GuestMemoryBound = EmulatorConfiguration.systemGuestMemoryBound
    ) -> Int {
        Self.steppedBound(bound(vCPUCount))
    }

    /// A bound of the runtime taken down onto the stepper's steps; zero stays
    /// zero, for it is no size to raise to the stepper's least.
    private static func steppedBound(_ bound: Int) -> Int {
        bound <= 0 ? 0 : steppedGuestMemoryMiB(bound, rounding: .down)
    }

    /// Takes guest RAM down to the bound of the vCPU count after the count
    /// went from `oldCount` to the current one. Raising the count lowers the
    /// bound, so RAM above it comes down to it, in the stepper's steps;
    /// lowering the count raises the bound and leaves RAM as it is.
    mutating func vCPUCountChanged(
        from oldCount: Int,
        bound: GuestMemoryBound = EmulatorConfiguration.systemGuestMemoryBound
    ) {
        guard vCPUCount > oldCount else { return }
        guestMemoryMiB = min(
            guestMemoryMiB,
            maximumGuestMemoryMiB(vCPUCount: vCPUCount, bound: bound)
        )
    }

    static var physicalProcessorCount: Int {
        max(ProcessInfo.processInfo.processorCount, 1)
    }

    /// The most vCPUs the settings offer, the default, and the most
    /// `KERNARIUM_VCPU_COUNT` can state on a device with this many physical
    /// cores: every core, at most the count the memory budget is measured for
    /// (`GuestProcessorLimit`).
    static func maximumVCPUCount(physicalProcessorCount: Int) -> Int {
        GuestProcessorLimit.vCPUs(physicalProcessorCount: physicalProcessorCount)
    }

    static func load(defaults: UserDefaults = .standard) -> Self {
        load(
            defaults: defaults,
            physicalProcessorCount: physicalProcessorCount,
            environment: ProcessInfo.processInfo.environment
        )
    }

    /// `guestMemoryBound` gives the most guest RAM for a vCPU count; a stored
    /// or default size above it for the loaded count is taken down to it. A
    /// size the environment states is kept as stated, for automation. The
    /// vCPU count defaults to the maximum for `physicalProcessorCount`; a
    /// stored count above it comes down to it, and the environment's must lie
    /// within it.
    static func load(
        defaults: UserDefaults,
        physicalProcessorCount: Int,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        documentsDirectory: URL = RootfsImage.documentsDirectory,
        guestMemoryBound: GuestMemoryBound =
            EmulatorConfiguration.systemGuestMemoryBound,
        defaultGuestMemory: DefaultGuestMemory =
            EmulatorConfiguration.systemDefaultGuestMemory
    ) -> Self {
        let maximumVCPUCount = Self.maximumVCPUCount(
            physicalProcessorCount: physicalProcessorCount
        )
        func stored(_ key: String, _ fallback: Int) -> Int {
            defaults.object(forKey: key) == nil
                ? fallback
                : defaults.integer(forKey: key)
        }
        func stored(_ key: String, _ fallback: Bool) -> Bool {
            defaults.object(forKey: key) == nil
                ? fallback
                : defaults.bool(forKey: key)
        }
        let storedVCPUCount = stored(Key.vCPUCount, maximumVCPUCount)
        let storedOverlaySizeGiB = stored(
            Key.overlaySizeGiB, defaultOverlaySizeGiB
        )
        let storedAndroidDiskSizeGiB = stored(
            Key.androidDiskSizeGiB, defaultAndroidDiskSizeGiB
        )
        let storedRootfsFilename =
            defaults.string(
                forKey: Key.rootfsFilename
            ) ?? RootfsImage.defaultFilename
        let storedRetinaMode = stored(Key.retinaMode, defaultRetinaMode)
        let storedAutoResizeGuest = stored(
            Key.autoResizeGuest, defaultAutoResizeGuest
        )
        let storedAutoBootLast = stored(Key.autoBootLast, false)
        let storedConsoleFontSize = stored(Key.consoleFontSize, defaultConsoleFontSize)
        let storedAndroidBootMode =
            AndroidBootMode(
                rawValue: UInt32(
                    clamping: stored(
                        Key.androidBootMode, Int(defaultAndroidBootMode.rawValue)
                    ))
            ) ?? defaultAndroidBootMode
        let environmentVCPUCount = environmentInteger(
            environment[vCPUEnvironmentKey], in: 1...maximumVCPUCount
        )
        let environmentGuestMemoryMiB = environmentInteger(
            environment[guestMemoryEnvironmentKey], in: guestMemoryRangeMiB
        ).flatMap { value in
            (value - guestMemoryRangeMiB.lowerBound) % guestMemoryStepMiB == 0
                ? value
                : nil
        }
        let environmentOverlaySizeGiB = environmentInteger(
            environment[overlaySizeEnvironmentKey], in: overlaySizeRangeGiB
        )
        let environmentAndroidDiskSizeGiB = environmentInteger(
            environment[androidDiskSizeEnvironmentKey],
            in: androidDiskSizeRangeGiB
        )
        func environmentFlag(_ key: String) -> Bool? {
            switch environment[key] {
            case "0"?: false
            case "1"?: true
            default: nil
            }
        }
        let environmentRetinaMode = environmentFlag(retinaEnvironmentKey)
        let environmentAutoResizeGuest = environmentFlag(
            autoResizeGuestEnvironmentKey
        )
        let environmentAndroidBootMode = environment[
            AndroidBootMode.environmentKey
        ].flatMap { AndroidBootMode(environmentValue: $0) }

        let rootfsFilename =
            RootfsImage.validatedFilename(
                storedRootfsFilename
            ) ?? RootfsImage.defaultFilename

        let vCPUCount =
            environmentVCPUCount
            ?? min(
                max(storedVCPUCount, 1), maximumVCPUCount
            )
        // A zero is no size: an earlier version saved the size shown where
        // none fit, so the default applies to it as to an absent key.
        let storedMemoryMiB = stored(Key.guestMemoryMiB, 0)
        let storedGuestMemoryMiB =
            storedMemoryMiB > 0
            ? storedMemoryMiB
            : defaultGuestMemory(vCPUCount)
        let gpuBudgetApplicationMiB =
            environmentInteger(
                environment[gpuBudgetApplicationEnvironmentKey],
                in: gpuBudgetParameterRangeMiB
            ) ?? defaultGPUBudgetApplicationMiB
        let gpuBudgetEngineMiB =
            environmentInteger(
                environment[gpuBudgetEngineEnvironmentKey],
                in: gpuBudgetParameterRangeMiB
            ) ?? defaultGPUBudgetEngineMiB
        let gpuBudgetHeadroomMiB =
            environmentInteger(
                environment[gpuBudgetHeadroomEnvironmentKey],
                in: gpuBudgetParameterRangeMiB
            ) ?? defaultGPUBudgetHeadroomMiB
        let maximumGuestMemoryMiB = steppedBound(guestMemoryBound(vCPUCount))

        return Self(
            vCPUCount: vCPUCount,
            guestMemoryMiB: environmentGuestMemoryMiB
                ?? min(
                    normalizedGuestMemoryMiB(storedGuestMemoryMiB),
                    maximumGuestMemoryMiB
                ),
            overlaySizeGiB: environmentOverlaySizeGiB
                ?? min(
                    max(storedOverlaySizeGiB, overlaySizeRangeGiB.lowerBound),
                    overlaySizeRangeGiB.upperBound
                ),
            androidDiskSizeGiB: environmentAndroidDiskSizeGiB
                ?? min(
                    max(
                        storedAndroidDiskSizeGiB,
                        androidDiskSizeRangeGiB.lowerBound
                    ),
                    androidDiskSizeRangeGiB.upperBound
                ),
            rootfsFilename: rootfsFilename,
            retinaMode: environmentRetinaMode ?? storedRetinaMode,
            autoResizeGuest: environmentAutoResizeGuest ?? storedAutoResizeGuest,
            androidBootMode: environmentAndroidBootMode ?? storedAndroidBootMode,
            autoBootLast: storedAutoBootLast,
            consoleFontSize: min(
                max(storedConsoleFontSize, consoleFontSizeRange.lowerBound),
                consoleFontSizeRange.upperBound
            ),
            gpuBudgetApplicationMiB: gpuBudgetApplicationMiB,
            gpuBudgetEngineMiB: gpuBudgetEngineMiB,
            gpuBudgetHeadroomMiB: gpuBudgetHeadroomMiB
        )
    }

    /// Gaming/Steam tuning: render at point resolution (a quarter of the
    /// Retina pixels), follow the view size, and use four vCPUs with the
    /// default RAM for that count, which leaves the host GPU budget its
    /// headroom instead of shrinking it to the floor.
    mutating func applyGamingPreset(
        maximumVCPUCount: Int,
        bound: GuestMemoryBound = EmulatorConfiguration.systemGuestMemoryBound,
        defaultGuestMemory: DefaultGuestMemory =
            EmulatorConfiguration.systemDefaultGuestMemory
    ) {
        retinaMode = false
        autoResizeGuest = true
        vCPUCount = min(4, max(1, maximumVCPUCount))
        guestMemoryMiB = min(
            defaultGuestMemory(vCPUCount),
            maximumGuestMemoryMiB(vCPUCount: vCPUCount, bound: bound)
        )
    }

    func save(defaults: UserDefaults = .standard) {
        defaults.set(vCPUCount, forKey: Key.vCPUCount)
        // A zero is not a size: it is the maximum where no size fits
        // (`guestMemoryBound`), shown for that launch alone, so the size
        // stored stays and a later launch with room starts from it, or from
        // the default where none was stored.
        if guestMemoryMiB > 0 {
            defaults.set(guestMemoryMiB, forKey: Key.guestMemoryMiB)
        }
        defaults.set(overlaySizeGiB, forKey: Key.overlaySizeGiB)
        defaults.set(androidDiskSizeGiB, forKey: Key.androidDiskSizeGiB)
        defaults.set(
            RootfsImage.validatedFilename(rootfsFilename) ?? RootfsImage.defaultFilename,
            forKey: Key.rootfsFilename
        )
        defaults.set(retinaMode, forKey: Key.retinaMode)
        defaults.set(autoResizeGuest, forKey: Key.autoResizeGuest)
        defaults.set(androidBootMode.rawValue, forKey: Key.androidBootMode)
        defaults.set(autoBootLast, forKey: Key.autoBootLast)
        defaults.set(consoleFontSize, forKey: Key.consoleFontSize)
    }

    private static func normalizedGuestMemoryMiB(_ value: Int) -> Int {
        steppedGuestMemoryMiB(value, rounding: .nearest)
    }

    /// `value` taken into the stepper's range and onto its steps.
    private static func steppedGuestMemoryMiB(
        _ value: Int,
        rounding: Rounding
    ) -> Int {
        let clamped = min(
            max(value, guestMemoryRangeMiB.lowerBound),
            guestMemoryRangeMiB.upperBound
        )
        let offset = clamped - guestMemoryRangeMiB.lowerBound
        let steps =
            switch rounding {
            case .nearest: (offset + guestMemoryStepMiB / 2) / guestMemoryStepMiB
            case .down: offset / guestMemoryStepMiB
            }
        return guestMemoryRangeMiB.lowerBound + steps * guestMemoryStepMiB
    }

    private enum Rounding {
        case nearest
        case down
    }

    private static func environmentInteger(
        _ value: String?,
        in range: ClosedRange<Int>
    ) -> Int? {
        guard let value, let parsed = Int(value), range.contains(parsed) else {
            return nil
        }
        return parsed
    }

    private enum Key {
        static let vCPUCount = "emulator.vCPUCount"
        static let guestMemoryMiB = "emulator.guestMemoryMiB"
        static let overlaySizeGiB = "emulator.overlaySizeGiB"
        static let androidDiskSizeGiB = "emulator.androidDiskSizeGiB"
        static let rootfsFilename = "emulator.rootfsFilename"
        static let retinaMode = "emulator.retinaMode"
        static let autoResizeGuest = "emulator.autoResizeGuest"
        static let androidBootMode = "emulator.androidBootMode"
        static let autoBootLast = "emulator.autoBootLast"
        static let consoleFontSize = "emulator.consoleFontSize"
    }
}

/// What the launcher was asked to boot, once the stored name has been resolved
/// against Documents.
enum GuestSelection {
    /// A single root filesystem image and the runtime profile it requires.
    case image(URL, flavor: GuestFlavor)
    /// A self-contained bundle carrying its own payload and writable disk.
    case bundle(GuestBundle)

    var flavor: GuestFlavor {
        switch self {
        case let .image(_, flavor):
            flavor
        case let .bundle(bundle):
            bundle.flavor
        }
    }
}

enum RootfsImage {
    /// An archive guest: a tar rootfs, or a `docker save` archive, unpacked
    /// into its per-image overlay by guest-init on first boot. Recognised by
    /// full (double) suffix, never by the last extension alone, so a bare
    /// `.gz`/`.xz` file is not a guest.
    enum ArchiveKind: Equatable {
        case tarRootfs
        case dockerArchive
    }

    /// Longest first, so `.docker.tar.gz` is not read as `.tar.gz`.
    private static let archiveSuffixes: [(suffix: String, kind: ArchiveKind)] = [
        (".docker.tar.gz", .dockerArchive),
        (".docker.tar.xz", .dockerArchive),
        (".docker.tar", .dockerArchive),
        (".tar.gz", .tarRootfs),
        (".tar.xz", .tarRootfs),
        (".tar", .tarRootfs),
    ]

    static func archiveKind(forFilename filename: String) -> ArchiveKind? {
        let lowered = filename.lowercased()
        for (suffix, kind) in archiveSuffixes where lowered.hasSuffix(suffix) {
            let stem = filename.dropLast(suffix.count)
            return stem.isEmpty || stem == "." ? nil : kind
        }
        return nil
    }

    /// The filename with its full guest suffix removed: `fedora.tar.xz` and
    /// `app.docker.tar.gz` lose every archive component, while a plain image
    /// loses only its one extension, as before. Overlay naming uses this, so
    /// an archive and its overlay share a stem.
    static func guestBaseName(forFilename filename: String) -> String {
        let lowered = filename.lowercased()
        for (suffix, _) in archiveSuffixes where lowered.hasSuffix(suffix) {
            return String(filename.dropLast(suffix.count))
        }
        return (filename as NSString).deletingPathExtension
    }

    /// The accepted KDE desktop image (tools/rootfs/desktop/images.json),
    /// which carries its own session setup. It applies only while the
    /// settings store no name: a stored name, `rootfs.erofs` included, is kept.
    static let defaultFilename = "kde-20260929-r2.erofs"
    static let environmentKey = "KERNARIUM_ROOTFS"

    nonisolated static var documentsDirectory: URL {
        FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        )[0]
    }

    /// The runtime names the image in a UBD kernel argument, which cannot
    /// carry kernel whitespace (including byte 0xa0, which the kernel's
    /// Latin-1 table counts), a double quote, a comma or a colon. Such a name
    /// is not offered, rather than failing to boot (darwin/device/block/
    /// ubd_path.hpp holds the same rule).
    static func namesOnKernelCommandLine(_ filename: String) -> Bool {
        !filename.utf8.contains { byte in
            (0x09...0x0d).contains(byte) || byte == 0x20 || byte == 0xa0 || byte == 0x22 || byte == 0x2c || byte == 0x3a
        }
    }

    static func validatedFilename(_ filename: String) -> String? {
        let pathExtension = (filename as NSString).pathExtension.lowercased()
        guard !filename.isEmpty,
            (filename as NSString).lastPathComponent == filename,
            namesOnKernelCommandLine(filename),
            pathExtension == "erofs" || pathExtension == "ext4" || pathExtension == "squashfs" || pathExtension == GuestBundle.pathExtension
                || archiveKind(forFilename: filename) != nil
        else {
            return nil
        }
        return filename
    }

    /// Resolves a stored name to what it actually is on disk. A bundle name is
    /// only accepted when its payload is complete, so the picker and the
    /// launcher agree on what can be booted.
    static func selection(
        named filename: String,
        in directory: URL = documentsDirectory,
        fileManager: FileManager = .default
    ) -> GuestSelection? {
        guard let validated = validatedFilename(filename) else { return nil }
        let url = directory.appendingPathComponent(validated)
        if (validated as NSString).pathExtension.lowercased() == GuestBundle.pathExtension {
            return GuestBundle.load(at: url, fileManager: fileManager)
                .map(GuestSelection.bundle)
        }
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return .image(url, flavor: .linux)
    }

    static func selectedFilename(
        configuredFilename: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        validatedFilename(environment[environmentKey] ?? configuredFilename)
    }

    static func availableFilenames(
        in directory: URL = documentsDirectory,
        fileManager: FileManager = .default
    ) -> [String] {
        let resourceKeys: [URLResourceKey] = [.isRegularFileKey]
        guard
            let urls = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: resourceKeys,
                options: [.skipsHiddenFiles]
            )
        else {
            return []
        }
        let images: [String] = urls.compactMap { url -> String? in
            guard let filename = validatedFilename(url.lastPathComponent),
                !OverlayDisk.isOverlayFilename(filename),
                let values = try? url.resourceValues(
                    forKeys: Set(resourceKeys)
                ),
                values.isRegularFile == true
            else {
                return nil
            }
            return filename
        }
        let bundles = GuestBundle.availableNames(
            in: directory, fileManager: fileManager
        )
        return (images + bundles).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }
}
