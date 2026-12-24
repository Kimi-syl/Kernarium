// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GuestHostCore
import SwiftUI
import UIKit

/// Whether the running guest executes on the JIT or the gadget
/// interpreter, as the runtime answered when the run started
/// (`kernarium_runtime_loader_prepare_jit`). Kernarium used to state no
/// engine at all, which the runtime resolved to gadgets every time:
/// a guest launched with JIT prepared still ran interpreted, silently.
/// Now the start asks for the JIT, states the engine it got, and this
/// is what the person sees.
enum GuestJitState: Equatable {
    /// No run has started in this process yet.
    case unknown
    /// The JIT's executable memory was prepared; native blocks run.
    case on
    /// No debugger prepared the JIT: the gadget interpreter runs,
    /// which is several times slower for CPU-bound guest code.
    case offNoDebugger
    /// A debugger prepared memory for another guest size; relaunching
    /// with JIT for this guest is the fix.
    case offOtherSettings
    /// This build or host has no JIT to prepare.
    case unsupported
    /// Preparation was attempted and failed.
    case failed
    /// The launch stated gadgets (`KERNARIUM_EXECUTION_ENGINE=gadgets`).
    case offByLaunch

    /// The runtime's `KERNARIUM_RUNTIME_JIT_` answer, by value so this
    /// file needs no runtime header: ready 0, unsupported 1,
    /// no-debugger 2, failed 3, other-settings 4, disabled 5.
    init(prepareAnswer: Int32) {
        switch prepareAnswer {
        case 0: self = .on
        case 1: self = .unsupported
        case 2: self = .offNoDebugger
        case 4: self = .offOtherSettings
        case 5: self = .offByLaunch
        default: self = .failed
        }
    }

    var isOn: Bool { self == .on }

    var title: String {
        switch self {
        case .unknown: "JIT not checked yet"
        case .on: "JIT on"
        case .offNoDebugger, .offOtherSettings, .failed: "JIT off — slow"
        case .unsupported: "JIT unavailable"
        case .offByLaunch: "JIT off (launch setting)"
        }
    }

    var message: String {
        switch self {
        case .unknown:
            "The engine is decided when a guest starts."
        case .on:
            "Guest code runs as native blocks."
        case .offNoDebugger:
            "No debugger prepared the JIT, so guest code runs on the "
                + "gadget interpreter. Relaunch Kernarium with JIT "
                + "(StikDebug, or LiveContainer's Launch with JIT) "
                + "for native speed."
        case .offOtherSettings:
            "The JIT was prepared for a different guest memory or CPU "
                + "count, so this run uses the gadget interpreter. "
                + "Relaunch with JIT to prepare it for this guest."
        case .unsupported:
            "This build cannot prepare executable memory, so guest "
                + "code runs on the gadget interpreter."
        case .failed:
            "JIT preparation failed, so guest code runs on the "
                + "gadget interpreter. Relaunch with JIT to retry."
        case .offByLaunch:
            "This launch asked for the gadget interpreter."
        }
    }

    var systemName: String {
        switch self {
        case .on: "bolt.fill"
        case .unknown: "bolt"
        default: "bolt.slash.fill"
        }
    }
}

/// The badge over a running guest: green when the JIT is on, an amber
/// warning when it is not. Tapping the warning dismisses it for this
/// run; the boot menu keeps the full explanation.
struct JitBadge: View {
    let state: GuestJitState
    let dismiss: () -> Void

    var body: some View {
        Button(action: dismiss) {
            HStack(spacing: 6) {
                Image(systemName: state.systemName)
                Text(state.title)
                    .font(.subheadline.weight(.semibold))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .foregroundStyle(state.isOn ? .green : .orange)
            .glassEffect(.regular, in: .capsule)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(state.title). \(state.message)")
        .accessibilityIdentifier("jitBadge")
    }
}

/// Whether the boot menu should ask an attached debugger to prepare
/// the JIT right now. StikDebug's universal script detaches after a
/// few seconds with no request, so waiting until a guest boots loses
/// it: the request has to go out as soon as the attach is seen. One
/// attempt per attach, never while a guest runs (the request stops
/// every thread and the engine cannot change mid-run), and never for
/// a launch that stated gadgets.
enum JitBootMenuLogic {
    static func shouldPrepare(
        debuggerAttached: Bool,
        alreadyPrepared: Bool,
        preparing: Bool,
        attemptedThisAttach: Bool,
        guestRunning: Bool,
        gadgetsLaunch: Bool,
        hasSelectedGuest: Bool
    ) -> Bool {
        debuggerAttached && !alreadyPrepared && !preparing
            && !attemptedThisAttach && !guestRunning && !gadgetsLaunch
            && hasSelectedGuest
    }
}

/// The boot menu's performance row. It watches for a debugger while
/// the menu is up — StikDebug attaches after the menu appears, so a
/// one-off check on appear goes stale — and asks it to prepare the
/// JIT immediately, before its script gives up and detaches. Once
/// prepared, the debugger is told to leave, so readiness is read
/// from the prepared memory, not from a debugger still being there.
struct JitBootMenuSection: View {
    /// A guest is running under this menu (switching): show the
    /// state, but do not ask a debugger for anything.
    var guestRunning = false

    private enum Phase: Equatable {
        case off
        case preparing
        case ready
        case failed(GuestJitState)
    }

    @State private var phase = Phase.off
    @State private var debuggerAttached = false
    @State private var attemptedThisAttach = false
    @State private var stikDebugOpenable = false

    private var gadgetsLaunch: Bool {
        ProcessInfo.processInfo.environment["KERNARIUM_EXECUTION_ENGINE"]
            == "gadgets"
    }

    var body: some View {
        Section {
            HStack(spacing: 12) {
                Image(
                    systemName: phase == .ready || phase == .preparing
                        ? "bolt.fill" : "bolt.slash.fill"
                )
                .foregroundStyle(
                    phase == .ready ? .green : .orange
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("bootMenuJitRow")
            if phase != .ready, phase != .preparing, !guestRunning,
                !gadgetsLaunch, stikDebugOpenable
            {
                Button("Turn on JIT with StikDebug") {
                    turnOnWithStikDebug()
                }
                .accessibilityIdentifier("bootMenuTurnOnJitButton")
            }
        } header: {
            Text("Performance")
        }
        .task {
            stikDebugOpenable =
                UIApplication.shared.canOpenURL(StikDebugRequest.probe)
            while !Task.isCancelled {
                refresh()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private var title: String {
        switch phase {
        case .ready: "JIT ready"
        case .preparing: "Preparing JIT…"
        case .off, .failed: "JIT off — slow"
        }
    }

    private var message: String {
        switch phase {
        case .ready:
            "Executable memory is prepared; the guest will run as "
                + "native blocks. The debugger has detached, as it "
                + "should."
        case .preparing:
            "Asking the attached debugger to prepare native "
                + "execution."
        case .failed(let state):
            state.message
        case .off:
            if gadgetsLaunch {
                "This launch asked for the gadget interpreter."
            } else if debuggerAttached {
                "A debugger is attached; preparing native execution "
                    + "for the selected guest."
            } else {
                "No debugger is attached, so guests run on the "
                    + "gadget interpreter. Turn on JIT with StikDebug, "
                    + "or relaunch with LiveContainer's Launch with JIT."
            }
        }
    }

    /// The selected guest's shape and flavour, as a boot of it would
    /// state them: its stored settings over the global ones.
    private func selectedGuest()
        -> (flavor: UInt32, memoryMiB: UInt32, vCPUs: UInt32)?
    {
        let global = EmulatorConfiguration.load()
        guard
            let selection = RootfsImage.selection(
                named: global.rootfsFilename
            )
        else { return nil }
        let configuration = GuestSettings.load(
            filename: global.rootfsFilename
        ).applied(to: global)
        return (
            selection.flavor.rawValue,
            UInt32(clamping: configuration.guestMemoryMiB),
            UInt32(clamping: configuration.vCPUCount)
        )
    }

    private func refresh() {
        let attached =
            kernarium_runtime_loader_debugger_attached() != 0
        debuggerAttached = attached
        if !attached, phase != .preparing {
            // The next attach is a fresh chance to ask.
            attemptedThisAttach = false
        }
        let guest = selectedGuest()
        let prepared = guest.map {
            kernarium_runtime_loader_jit_matches_prepared(
                $0.memoryMiB, $0.vCPUs
            ) != 0
        } ?? false
        if prepared {
            phase = .ready
            return
        }
        if phase == .ready {
            phase = .off
        }
        guard
            JitBootMenuLogic.shouldPrepare(
                debuggerAttached: attached,
                alreadyPrepared: prepared,
                preparing: phase == .preparing,
                attemptedThisAttach: attemptedThisAttach,
                guestRunning: guestRunning,
                gadgetsLaunch: gadgetsLaunch,
                hasSelectedGuest: guest != nil
            ), let guest
        else { return }
        attemptedThisAttach = true
        phase = .preparing
        KernariumLog.shared.record(
            "debugger attached; preparing JIT for "
                + "\(guest.memoryMiB) MiB, \(guest.vCPUs) vCPUs"
        )
        Task.detached(priority: .userInitiated) {
            // Selecting latches the flavour for the process, as the
            // boot of this guest would; without it prepare_jit has
            // no runtime to ask and answers unsupported.
            let answer: Int32 =
                if kernarium_runtime_loader_select(guest.flavor) == 0 {
                    kernarium_runtime_loader_prepare_jit(
                        1, guest.memoryMiB, guest.vCPUs
                    )
                } else {
                    1
                }
            await MainActor.run {
                let state = GuestJitState(prepareAnswer: answer)
                phase = state.isOn ? .ready : .failed(state)
                KernariumLog.shared.record("JIT \(state.title)")
            }
        }
    }

    private func turnOnWithStikDebug() {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier,
            let url = StikDebugRequest.url(
                bundleIdentifier: bundleIdentifier,
                processIdentifier: getpid()
            )
        else { return }
        attemptedThisAttach = false
        if case .failed = phase { phase = .off }
        KernariumLog.shared.record("asking StikDebug to turn on JIT")
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
}

/// Tier 1 dual-running, explained where guests are picked: a second
/// system inside the running guest, in namespaces, at native kernel
/// speed. The guest-side helper is installed by the boot /init as
/// /usr/local/bin/kernarium-container.
struct ContainersSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let commands = [
        (
            "Unpack a rootfs (LXC/Docker export)",
            "kernarium-container unpack alpine.tar.xz alpine"
        ),
        ("Run it beside the guest", "kernarium-container run alpine"),
        (
            "Run one command, capped, no network",
            "kernarium-container run --net=none --memory=512M alpine /bin/sh"
        ),
        ("List containers", "kernarium-container list"),
        (
            "Or use Docker inside the guest",
            "docker run -it alpine"
        ),
    ]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(
                        "Two live kernels is a runtime redesign, but a "
                            + "second system rarely needs one: containers "
                            + "inside the guest get their own rootfs, "
                            + "processes and hostname at native kernel "
                            + "speed, sharing the guest's RAM."
                    )
                    .font(.subheadline)
                }
                Section("In the guest terminal") {
                    ForEach(commands, id: \.0) { title, command in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Text(command)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                }
                Section {
                    Text(
                        "Containers live in "
                            + "/var/lib/kernarium-containers in the "
                            + "guest, so they persist with its overlay. "
                            + "Docker and LXC installed in the guest work "
                            + "too; their state is already bound beside "
                            + "the overlay."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Containers")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
