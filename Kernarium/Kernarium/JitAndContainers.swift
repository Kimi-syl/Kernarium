// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import SwiftUI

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

/// The boot menu's performance row: whether a debugger is attached now
/// (the precondition for JIT), before any guest starts.
struct JitBootMenuSection: View {
    @State private var debuggerAttached = false

    var body: some View {
        Section {
            HStack(spacing: 12) {
                Image(
                    systemName: debuggerAttached
                        ? "bolt.fill" : "bolt.slash.fill"
                )
                .foregroundStyle(debuggerAttached ? .green : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        debuggerAttached
                            ? "JIT ready to prepare" : "JIT off — slow"
                    )
                    Text(
                        debuggerAttached
                            ? "A debugger is attached; the guest will "
                                + "ask it to prepare native execution."
                            : "No debugger is attached, so guests run "
                                + "on the gadget interpreter. Relaunch "
                                + "with JIT (StikDebug, or "
                                + "LiveContainer's Launch with JIT)."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("bootMenuJitRow")
        } header: {
            Text("Performance")
        }
        .onAppear {
            debuggerAttached =
                kernarium_runtime_loader_debugger_attached() != 0
        }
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
