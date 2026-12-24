// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GuestHostCore
import UIKit

/// iOS can reclaim a suspended application without running any more of its
/// code, and a guest's writable images are ordinary host files that nothing
/// else will flush. Every lifecycle edge that can precede a reclaim therefore
/// pushes what the guest has already written through to storage while the app
/// is still scheduled.
///
/// This is the host half of durability. Pages still dirty inside the guest are
/// written back by the guest kernel on its own schedule; nothing outside it can
/// force that.
@MainActor
final class GuestPersistence {
    static let shared = GuestPersistence()

    /// Long enough for a flush of a few images to finish, short enough that the
    /// app never looks wedged to the watchdog if storage is busy.
    private static let terminationBudget = DispatchTimeInterval.seconds(4)

    private let queue = DispatchQueue(
        label: "com.imxieyi.Kernarium.guest-sync",
        qos: .userInitiated
    )
    private var observers: [NSObjectProtocol] = []

    private init() {}

    /// What the application does about the background: the policy and the
    /// facilities it acts through. Created by `startObserving`.
    private(set) var background: BackgroundController?

    /// What the guest is asked to do at a lifecycle edge.
    enum Departure {
        /// Write back, but keep running. Losing focus is not losing the
        /// process, and freezing the guest for it would stall a user who is
        /// about to come straight back.
        case flush
        /// Write back and enter full system suspend. Backgrounding is the
        /// point after which iOS may never schedule this process again, and a
        /// guest left running would dirty what was just written back.
        case quiesce
    }

    /// - Parameter guest: the name the running guest's background mode is
    ///   stored under.
    func startObserving(
        guest: @escaping () -> String?,
        pictureInPicture: (any PictureInPictureWindow)? = nil
    ) {
        guard observers.isEmpty else { return }
        let settings = BackgroundSettings()
        let effects = SystemBackgroundEffects(
            persistence: self,
            pictureInPicture: pictureInPicture
        )
        let controller = BackgroundController(effects: effects) {
            guest().map(settings.mode(forGuest:)) ?? .off
        }
        background = controller
        pictureInPicture?.events = controller
        let edges: [(Notification.Name, @MainActor () -> Void)] = [
            (
                UIApplication.willResignActiveNotification,
                {
                    // A write-back is a console request, which ends the
                    // suspension of a guest paused for space.
                    guard self.background?.spaceHeld != true else { return }
                    self.flush(
                        reason: "inactive",
                        departure: .flush,
                        waitingUntil: nil
                    )
                }
            ),
            (
                UIApplication.didEnterBackgroundNotification,
                {
                    BackgroundSession.shared.didEnterBackground()
                    self.background?.didEnterBackground()
                }
            ),
            (
                UIApplication.didBecomeActiveNotification,
                {
                    self.background?.didBecomeActive()
                }
            ),
            (
                UIApplication.willTerminateNotification,
                {
                    BackgroundSession.shared.willTerminate()
                    // A guest paused for space has written everything back, and
                    // a quiesce would write its RAM to a device short of space.
                    guard self.background?.spaceHeld != true else { return }
                    self.flush(
                        reason: "terminating",
                        departure: .quiesce,
                        waitingUntil: .now() + Self.terminationBudget
                    )
                }
            ),
            (
                UIApplication.willEnterForegroundNotification,
                {
                    // The policy resumes a quiesced guest, which the session
                    // must know has begun before it may drop its marker.
                    self.background?.willEnterForeground()
                    BackgroundSession.shared.willEnterForeground()
                }
            ),
        ]
        observers = edges.map { name, edge in
            NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated(edge)
            }
        }
    }

    /// Resumes on the flush queue, behind any quiesce still in flight. A quick
    /// return to the app would otherwise hold the main thread until that
    /// quiesce finished, and resuming first would leave the guest suspended.
    ///
    /// A guest whose hibernated RAM cannot be restored ends the process inside
    /// this call, so the session keeps its background marker until it returns.
    func resumeGuest() {
        BackgroundSession.shared.guestResumeStarted()
        queue.async {
            kernarium_runtime_loader_resume()
            Task { @MainActor in
                BackgroundSession.shared.guestResumeFinished()
            }
        }
    }

    /// Like `resumeGuest()`, and says on the main actor when the guest is back.
    func resumeGuest(finished: @escaping @MainActor () -> Void) {
        BackgroundSession.shared.guestResumeStarted()
        queue.async {
            kernarium_runtime_loader_resume()
            Task { @MainActor in
                BackgroundSession.shared.guestResumeFinished()
                finished()
            }
        }
    }

    /// Quiesces the guest for a hibernate-swap: writeback, suspend, and
    /// on a physical device RAM hibernation, then resumes it so it can
    /// power off cleanly. The RAM image belongs to the live run and
    /// cannot be held while another guest boots, so this leg proves the
    /// guest settled and measures the hibernation; it does not keep the
    /// guest resident. Says on the main actor what the quiesce reported
    /// and how long quiesce plus resume took.
    func hibernateForSwap(
        finished: @escaping @MainActor (GuestSettle, TimeInterval) -> Void
    ) {
        let assertion = BackgroundTaskAssertion(named: "guest-sync")
        queue.async {
            let started = Date()
            let settle = GuestSettle.quiesce()
            kernarium_runtime_loader_resume()
            let elapsed = Date().timeIntervalSince(started)
            Task { @MainActor in
                print(
                    "Kernarium: "
                        + settle.logLine(reason: "hibernate-swap")
                )
                assertion.end()
                finished(settle, elapsed)
            }
        }
    }

    /// Writes the guest's storage back and suspends it with its RAM kept in
    /// the process, for a device too short of space for a hibernation image,
    /// behind whatever the queue already holds. Says on the main actor once
    /// the runtime has returned.
    func quiesceResident(
        reason: String,
        finished: @escaping @MainActor () -> Void
    ) {
        let assertion = BackgroundTaskAssertion(named: "guest-sync")
        queue.async {
            let settle = GuestSettle.quiesceResident()
            Task { @MainActor in
                print("Kernarium: " + settle.logLine(reason: reason, kept: "RAM kept"))
                assertion.end()
                finished()
            }
        }
    }

    /// Switches the guest's periodic page-cache trimming through `set` on the
    /// flush queue, behind any write-back or quiesce already asked for. The
    /// switch may wait for the guest's console, and one made while the guest
    /// is quiesced reaches it on resume.
    func setPageCacheTrimming(
        _ enabled: Bool,
        through set: @escaping @Sendable (Int32) -> Int32
    ) {
        queue.async {
            let result = set(enabled ? 1 : 0)
            print(
                "Kernarium: guest page-cache trimming " + "\(enabled ? "on" : "off") (\(result))"
            )
        }
    }

    /// Asks the runtime to stop the run `stop` belongs to, off the main actor:
    /// the request may wait for a guest being restored or for the runtime's
    /// own lock. It goes through the queue of the other guest requests, so it
    /// comes after a write-back or a suspension that was asked for before it,
    /// and is made again until the run ends, with the guest's write-back
    /// before the first that reaches one (`GuestStopDelivery`).
    ///
    /// `runtime` is the runtime's write-back and stop, and `interval` how long
    /// after a request it is made again. A test supplies its own of both.
    func deliverStop(
        _ stop: RunStop,
        every interval: DispatchTimeInterval = GuestStopDelivery.interval,
        runtime: GuestStopDelivery.Runtime = .loader
    ) {
        GuestStopDelivery.deliver(
            stop, on: queue, every: interval,
            settle: {
                GuestStopDelivery.settleBeforeStop(
                    for: stop, logPrefix: "Kernarium: ", runtime: runtime
                )
            },
            request: runtime.requestStop
        )
    }

    func stopObserving() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
    }

    /// Writes the guest's storage back, and suspends it for `.quiesce`.
    ///
    /// - Parameter waitingUntil: when to stop holding the main thread for the
    ///   flush to finish, or nil to return at once. Backgrounding and
    ///   termination wait, because the process may not be scheduled again;
    ///   merely losing focus does not, since the app keeps running and the
    ///   flush would only stall the UI.
    func flush(
        reason: String,
        departure: Departure,
        waitingUntil deadline: DispatchTime?
    ) {
        let assertion = BackgroundTaskAssertion(named: "guest-sync")
        let finished = DispatchSemaphore(value: 0)
        queue.async {
            let settle =
                switch departure {
                case .flush: GuestSettle.sync()
                case .quiesce: GuestSettle.quiesce()
                }
            finished.signal()
            Task { @MainActor in
                print("Kernarium: " + settle.logLine(reason: reason))
                assertion.end()
            }
        }
        if let deadline {
            _ = finished.wait(timeout: deadline)
        }
    }
}

/// A background-task assertion that keeps the process scheduled until it
/// ends: the caller ends it, or iOS expires it. Ending it twice is harmless.
@MainActor
final class BackgroundTaskAssertion: BackgroundCancellable {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init(named name: String) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
            self.end()
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }

    func cancel() {
        end()
    }
}

/// Pausing a guest for want of space on the real runtime, on the queue the
/// other guest requests share so that a quick resume comes after the suspend.
@MainActor
final class SystemSpacePauseEffects: SpacePauseEffects {
    private let persistence: GuestPersistence
    /// Statistics requests wait for the guest and never overlap.
    private let statisticsQueue = DispatchQueue(
        label: "com.imxieyi.Kernarium.space-statistics",
        qos: .utility
    )

    init(persistence: GuestPersistence) {
        self.persistence = persistence
    }

    func resumeGuest(finished: @escaping @MainActor () -> Void) {
        persistence.resumeGuest(finished: finished)
    }

    func suspendGuestResident(
        reason: String,
        finished: @escaping @MainActor () -> Void
    ) {
        persistence.quiesceResident(reason: reason, finished: finished)
    }

    func guestProcessorTime() async -> UInt64? {
        await withCheckedContinuation { continuation in
            statisticsQueue.async {
                var reading = kernarium_runtime_statistics()
                reading.struct_size = UInt32(
                    MemoryLayout<kernarium_runtime_statistics>.size
                )
                let answered =
                    kernarium_runtime_loader_read_statistics(&reading) == 0
                continuation.resume(
                    returning: answered ? reading.processor_time_ns : nil
                )
            }
        }
    }
}

/// The runtime's request gate for the guest's GPU.
nonisolated struct RuntimeGPUGate: GuestGPUGate {
    func hold() {
        let result = kernarium_runtime_loader_set_gpu_hold(1)
        print("Kernarium: guest GPU requests held on background (\(result))")
    }

    func hold(within left: TimeInterval) {
        // A value of 3 or more is the milliseconds the caller's deadline leaves:
        // the runtime's camera wait takes what is left after the drain's second,
        // which the deadline does not shorten.
        let milliseconds = Int32(clamping: Int((left * 1000).rounded(.down)))
        let result = kernarium_runtime_loader_set_gpu_hold(max(3, milliseconds))
        print(
            "Kernarium: guest GPU requests held on background, \(milliseconds) ms left (\(result))"
        )
    }

    func release() {
        let result = kernarium_runtime_loader_set_gpu_hold(0)
        print("Kernarium: guest GPU requests released (\(result))")
    }
}

/// The background policy's effects on the real guest, display and system.
@MainActor
final class SystemBackgroundEffects: BackgroundEffects {
    private final class Token: BackgroundCancellable {
        private var action: (@MainActor () -> Void)?

        init(_ action: @escaping @MainActor () -> Void) {
            self.action = action
        }

        func cancel() {
            action?()
            action = nil
        }
    }

    private let persistence: GuestPersistence
    private let window: (any PictureInPictureWindow)?
    private let pageCacheTrimming: @Sendable (Int32) -> Int32
    let gpuHold: GuestGPUHold

    /// - Parameters:
    ///   - pageCacheTrimming: the runtime's trimming switch.
    ///   - gpuHold: the hold on the guest's GPU requests, the runtime's gate
    ///     unless a test brings its own.
    ///
    ///   The unit tests replace both.
    init(
        persistence: GuestPersistence,
        pictureInPicture: (any PictureInPictureWindow)?,
        pageCacheTrimming: @escaping @Sendable (Int32) -> Int32 = {
            kernarium_runtime_loader_set_page_cache_trimming($0)
        },
        gpuHold: GuestGPUHold = GuestGPUHold(gate: RuntimeGPUGate())
    ) {
        self.persistence = persistence
        window = pictureInPicture
        self.pageCacheTrimming = pageCacheTrimming
        self.gpuHold = gpuHold
    }

    func flushGuest(until deadline: DispatchTime?) {
        persistence.flush(
            reason: "background",
            departure: .flush,
            waitingUntil: deadline
        )
    }

    func quiesceGuest(reason: String, until deadline: DispatchTime?) {
        persistence.flush(
            reason: reason,
            departure: .quiesce,
            waitingUntil: deadline
        )
    }

    func resumeGuest() {
        persistence.resumeGuest()
    }

    func setPageCacheTrimming(_ enabled: Bool) {
        persistence.setPageCacheTrimming(enabled, through: pageCacheTrimming)
    }

    func setBackgroundThrottle(_ enabled: Bool) {
        guard enabled == false || BackgroundSettings().throttlesKeptGuest else {
            return
        }
        let changed = kernarium_runtime_loader_set_background_throttle(
            enabled ? 1 : 0
        )
        print(
            "Kernarium: guest vCPUs \(enabled ? "throttled" : "restored") " + "(\(changed) thread(s))"
        )
    }

    var pictureInPictureCanStart: Bool { window?.canStart ?? false }
    var pictureInPictureActive: Bool { window?.isActive ?? false }

    func stopPictureInPicture() {
        window?.stop()
    }

    func keepScheduled(named name: String) -> any BackgroundCancellable {
        BackgroundTaskAssertion(named: name)
    }

    func schedule(
        after seconds: TimeInterval,
        _ action: @escaping @MainActor () -> Void
    ) -> any BackgroundCancellable {
        let timer = Timer(timeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated { action() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return Token { timer.invalidate() }
    }
}
