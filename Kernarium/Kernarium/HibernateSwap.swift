// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import SwiftUI

/// One completed hibernate-swap: the running guest was quiesced (on a
/// physical device that hibernates its RAM to a temporary image), resumed
/// only long enough to power off cleanly, and the chosen guest booted in
/// the same process.
///
/// This is the measurable Tier 2 step, not a resident second guest: the
/// first guest's RAM image is tied to its live run, so it cannot stay
/// held while another guest boots. What survives the swap is the first
/// guest's disk state, confirmed settled before the switch, plus this
/// record of how long each leg took — the numbers that decide whether a
/// true resident swap is worth building.
struct HibernateSwapRecord: Codable, Equatable {
    let fromFilename: String
    let toFilename: String
    let startedAt: Date
    /// Quiesce (writeback, suspend, RAM hibernation) plus the resume
    /// that let the guest power off.
    let hibernateSeconds: TimeInterval
    /// Clean power-off of the first guest, once asked.
    let shutdownSeconds: TimeInterval
    /// Request to the second guest's run starting.
    let totalSeconds: TimeInterval

    /// The guest a swap back would return to, when `running` is the
    /// guest this swap booted.
    func swapBackTarget(running: String?) -> String? {
        running == toFilename ? fromFilename : nil
    }

    var summary: String {
        "Last swap \(fromFilename) → \(toFilename): "
            + "hibernate \(Self.seconds(hibernateSeconds)), "
            + "shutdown \(Self.seconds(shutdownSeconds)), "
            + "total \(Self.seconds(totalSeconds))"
    }

    private static func seconds(_ value: TimeInterval) -> String {
        value.formatted(.number.precision(.fractionLength(1))) + " s"
    }
}

/// A hibernate-swap in flight, from request to the second guest starting.
struct PendingHibernateSwap: Equatable {
    let fromFilename: String
    let toFilename: String
    let startedAt: Date
    var hibernateSeconds: TimeInterval?
    var powerOffStartedAt: Date?

    init(fromFilename: String, toFilename: String, startedAt: Date) {
        self.fromFilename = fromFilename
        self.toFilename = toFilename
        self.startedAt = startedAt
    }

    /// Whether this pair can swap at all, before flavour and presence
    /// checks the launcher owns.
    static func isValidPair(from: String?, to: String) -> Bool {
        guard let from, !from.isEmpty, !to.isEmpty else { return false }
        return from != to
    }

    /// The record for a swap whose second guest has started, or nil
    /// when a leg never ran.
    func completed(at date: Date) -> HibernateSwapRecord? {
        guard let hibernateSeconds, let powerOffStartedAt else {
            return nil
        }
        return HibernateSwapRecord(
            fromFilename: fromFilename,
            toFilename: toFilename,
            startedAt: startedAt,
            hibernateSeconds: hibernateSeconds,
            shutdownSeconds: max(0, date.timeIntervalSince(powerOffStartedAt)),
            totalSeconds: max(0, date.timeIntervalSince(startedAt))
        )
    }
}

/// The last completed swap, kept so the boot menu can offer the swap
/// back and show what the last one cost.
enum HibernateSwapStore {
    private static let key = "hibernateSwap.lastRecord"

    static func load(
        defaults: UserDefaults = .standard
    ) -> HibernateSwapRecord? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(HibernateSwapRecord.self, from: data)
    }

    static func save(
        _ record: HibernateSwapRecord,
        defaults: UserDefaults = .standard
    ) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        defaults.set(data, forKey: key)
    }
}

/// The boot menu's hibernate-swap row: what the last swap cost, and a
/// one-tap swap back while the guest it booted is running.
struct HibernateSwapRow: View {
    let runningFilename: String?
    let hibernateBoot: ((String) -> Void)?

    @State private var record: HibernateSwapRecord?

    var body: some View {
        Group {
            if let record {
                VStack(alignment: .leading, spacing: 6) {
                    Text(record.summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let target = record.swapBackTarget(
                        running: runningFilename
                    ), let hibernateBoot {
                        Button {
                            hibernateBoot(target)
                        } label: {
                            Label(
                                "Hibernate & swap back to \(target)",
                                systemImage: "arrow.triangle.swap"
                            )
                        }
                        .accessibilityIdentifier("bootMenuHibernateSwapBack")
                    }
                }
            } else {
                Text(
                    "Hibernate & switch quiesces the running guest "
                        + "(its RAM hibernates on device), confirms its "
                        + "storage settled, then boots the other guest. "
                        + "Disk state survives; RAM does not yet."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
        .onAppear { record = HibernateSwapStore.load() }
    }
}
