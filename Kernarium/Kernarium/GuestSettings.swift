// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Settings that belong to one guest rather than to the application: the
/// memory and disk size it boots with, and whether it is the guest that
/// boots automatically at launch. Stored as one JSON dictionary keyed by
/// filename, so rename and delete can carry or drop an entry with its file.
/// A field left nil follows the global setting.
struct GuestSettings: Codable, Equatable {
    var guestMemoryMiB: Int?
    var overlaySizeGiB: Int?
    var androidDiskSizeGiB: Int?
    var autoBoot = false
    /// Pinned guests sort first in the boot menu library.
    var pinned = false
    /// When this guest last started booting, for library sorting.
    var lastBootedAt: Date?

    init(
        guestMemoryMiB: Int? = nil,
        overlaySizeGiB: Int? = nil,
        androidDiskSizeGiB: Int? = nil,
        autoBoot: Bool = false,
        pinned: Bool = false,
        lastBootedAt: Date? = nil
    ) {
        self.guestMemoryMiB = guestMemoryMiB
        self.overlaySizeGiB = overlaySizeGiB
        self.androidDiskSizeGiB = androidDiskSizeGiB
        self.autoBoot = autoBoot
        self.pinned = pinned
        self.lastBootedAt = lastBootedAt
    }

    // Tolerant decoding: settings written before a field existed still load.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guestMemoryMiB = try container.decodeIfPresent(
            Int.self, forKey: .guestMemoryMiB)
        overlaySizeGiB = try container.decodeIfPresent(
            Int.self, forKey: .overlaySizeGiB)
        androidDiskSizeGiB = try container.decodeIfPresent(
            Int.self, forKey: .androidDiskSizeGiB)
        autoBoot = try container.decodeIfPresent(
            Bool.self, forKey: .autoBoot) ?? false
        pinned = try container.decodeIfPresent(
            Bool.self, forKey: .pinned) ?? false
        lastBootedAt = try container.decodeIfPresent(
            Date.self, forKey: .lastBootedAt)
    }

    static let defaultsKey = "emulator.perGuestSettings.v1"

    static func all(
        defaults: UserDefaults = .standard
    ) -> [String: GuestSettings] {
        guard let data = defaults.data(forKey: defaultsKey),
            let decoded = try? JSONDecoder().decode(
                [String: GuestSettings].self, from: data
            )
        else { return [:] }
        return decoded
    }

    static func load(
        filename: String,
        defaults: UserDefaults = .standard
    ) -> GuestSettings {
        all(defaults: defaults)[filename] ?? GuestSettings()
    }

    func save(filename: String, defaults: UserDefaults = .standard) {
        var entries = Self.all(defaults: defaults)
        entries[filename] = self
        Self.store(entries, defaults: defaults)
    }

    static func remove(filename: String, defaults: UserDefaults = .standard) {
        var entries = all(defaults: defaults)
        guard entries.removeValue(forKey: filename) != nil else { return }
        store(entries, defaults: defaults)
    }

    static func rename(
        from oldName: String,
        to newName: String,
        defaults: UserDefaults = .standard
    ) {
        var entries = all(defaults: defaults)
        guard let entry = entries.removeValue(forKey: oldName) else { return }
        entries[newName] = entry
        store(entries, defaults: defaults)
    }

    /// The guest marked auto-boot, if exactly one is. Marking a guest
    /// clears the mark on every other, so this is the first by name only
    /// as a tie-break for entries written before that rule.
    static func autoBootFilename(
        defaults: UserDefaults = .standard
    ) -> String? {
        all(defaults: defaults)
            .filter { $0.value.autoBoot }
            .map(\.key)
            .sorted()
            .first
    }

    /// Marks `filename` as the auto-boot guest, or clears every mark when
    /// it is nil.
    static func setAutoBoot(
        filename: String?,
        defaults: UserDefaults = .standard
    ) {
        var entries = all(defaults: defaults)
        for key in entries.keys {
            entries[key]?.autoBoot = key == filename
        }
        if let filename, entries[filename] == nil {
            entries[filename] = GuestSettings(autoBoot: true)
        }
        store(entries, defaults: defaults)
    }

    private static func store(
        _ entries: [String: GuestSettings],
        defaults: UserDefaults
    ) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: defaultsKey)
    }

    /// Lays this guest's settings over the global configuration for a boot.
    /// Values are clamped to the same ranges the settings offer.
    func applied(to configuration: EmulatorConfiguration) -> EmulatorConfiguration {
        var result = configuration
        if let guestMemoryMiB {
            result.guestMemoryMiB = min(
                max(guestMemoryMiB, EmulatorConfiguration.guestMemoryRangeMiB.lowerBound),
                max(
                    EmulatorConfiguration.guestMemoryRangeMiB.lowerBound,
                    result.maximumGuestMemoryMiB(vCPUCount: result.vCPUCount)
                )
            )
        }
        if let overlaySizeGiB {
            result.overlaySizeGiB = min(
                max(overlaySizeGiB, EmulatorConfiguration.overlaySizeRangeGiB.lowerBound),
                EmulatorConfiguration.overlaySizeRangeGiB.upperBound
            )
        }
        if let androidDiskSizeGiB {
            result.androidDiskSizeGiB = min(
                max(androidDiskSizeGiB, EmulatorConfiguration.androidDiskSizeRangeGiB.lowerBound),
                EmulatorConfiguration.androidDiskSizeRangeGiB.upperBound
            )
        }
        return result
    }
}
