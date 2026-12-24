// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Testing
@testable import Kernarium

/// Hibernate-swap is the measurable Tier 2 step: quiesce, confirm the
/// storage settled, power off, boot the other guest, and record what
/// each leg took. The record is what offers the swap back.
struct HibernateSwapTests {
    @Test
    func aPairNeedsTwoDifferentGuests() {
        #expect(PendingHibernateSwap.isValidPair(from: "a.ext4", to: "b.ext4"))
        #expect(!PendingHibernateSwap.isValidPair(from: "a.ext4", to: "a.ext4"))
        #expect(!PendingHibernateSwap.isValidPair(from: nil, to: "b.ext4"))
        #expect(!PendingHibernateSwap.isValidPair(from: "", to: "b.ext4"))
        #expect(!PendingHibernateSwap.isValidPair(from: "a.ext4", to: ""))
    }

    @Test
    func anUnfinishedSwapHasNoRecord() {
        let start = Date(timeIntervalSince1970: 1_000)
        var pending = PendingHibernateSwap(
            fromFilename: "a.ext4", toFilename: "b.ext4", startedAt: start
        )
        #expect(pending.completed(at: start.addingTimeInterval(10)) == nil)
        pending.hibernateSeconds = 4
        #expect(pending.completed(at: start.addingTimeInterval(10)) == nil)
    }

    @Test
    func aCompletedSwapRecordsItsLegsAndSwapBack() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        var pending = PendingHibernateSwap(
            fromFilename: "a.ext4", toFilename: "b.ext4", startedAt: start
        )
        pending.hibernateSeconds = 4
        pending.powerOffStartedAt = start.addingTimeInterval(4)
        let record = try #require(
            pending.completed(at: start.addingTimeInterval(11))
        )
        #expect(record.hibernateSeconds == 4)
        #expect(record.shutdownSeconds == 7)
        #expect(record.totalSeconds == 11)
        #expect(record.swapBackTarget(running: "b.ext4") == "a.ext4")
        #expect(record.swapBackTarget(running: "a.ext4") == nil)
        #expect(record.swapBackTarget(running: nil) == nil)
        #expect(record.summary.contains("a.ext4"))
        #expect(record.summary.contains("b.ext4"))
    }

    @Test
    func theLastSwapSurvivesTheStore() throws {
        let suite = "hibernate-swap-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(HibernateSwapStore.load(defaults: defaults) == nil)
        let record = HibernateSwapRecord(
            fromFilename: "a.ext4",
            toFilename: "b.ext4",
            startedAt: Date(timeIntervalSince1970: 1_000),
            hibernateSeconds: 4,
            shutdownSeconds: 7,
            totalSeconds: 11
        )
        HibernateSwapStore.save(record, defaults: defaults)
        #expect(HibernateSwapStore.load(defaults: defaults) == record)
    }
}
