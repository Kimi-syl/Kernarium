// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import Foundation
import GuestHostCore
import MetalKit
import SwiftUI

struct ContentView: View {
    @StateObject private var serialConsole = SerialConsoleController()
    @ObservedObject private var launcher = EmulatorLauncher.shared
    @ObservedObject private var backgroundSession = BackgroundSession.shared
    @ObservedObject private var spacePause = GuestSpacePause.shared
    @State private var guestViewMode = GuestViewMode.defaultMode
    /// Whether the framebuffer holds the keyboard. Only the framebuffer
    /// mode sets it; the serial console's keyboard is its terminal's focus.
    @State private var framebufferKeyboardVisible = false
    @State private var specialKeysExpanded = false
    @StateObject private var snippetStore = CommandSnippetStore()
    @State private var snippetsPresented = false
    @State private var settingsPresented = false
    @State private var switchMenuPresented = false
    @State private var shutdownConfirmationPresented = false
    /// A shutdown ask the guest has not answered within the bound:
    /// the escalation offer (force stop, or keep waiting).
    @State private var shutdownEscalationPresented = false
    @State private var shutdownWatch: Task<Void, Never>?
    /// Whether the window scene fills the screen. Until the view is in a
    /// scene, it is taken to be a window, which is the system's own default.
    @State private var sceneCoversScreen = false
    @Namespace private var floatingButtonNamespace

    var body: some View {
        ZStack(alignment: .trailing) {
            ZStack {
                GuestPictureInPictureAnchor(window: .shared)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)

                GuestDisplayView(
                    keyboardVisible: $framebufferKeyboardVisible,
                    scale: EmulatorLauncher.shared.displayScale,
                    stylus: EmulatorLauncher.shared.stylus
                ) { view, geometry in
                    EmulatorLauncher.shared.start(view: view, geometry: geometry)
                }
                .opacity(guestViewMode == .framebuffer ? 1 : 0)
                .allowsHitTesting(guestViewMode == .framebuffer)
                .accessibilityHidden(guestViewMode != .framebuffer)
                .accessibilityIdentifier("framebufferView")

                SerialConsoleView(
                    controller: serialConsole,
                    isVisible: guestViewMode == .serialConsole
                )
                .opacity(guestViewMode == .serialConsole ? 1 : 0)
                .allowsHitTesting(guestViewMode == .serialConsole)
                .accessibilityHidden(guestViewMode != .serialConsole)

                if let missing = launcher.missingRootfs {
                    MissingRootfsNotice(filename: missing)
                        .padding()
                } else if let refusal = launcher.memoryRefusal {
                    MemoryRefusalNotice(
                        reason: refusal,
                        sizesOffered: EmulatorConfiguration
                            .guestMemoryCeilingMiB > 0
                    )
                    .padding()
                } else if let shortage = launcher.startShortage {
                    StartShortageNotice(shortage: shortage) {
                        launcher.retryStart()
                    }
                    .padding()
                } else if case let .ended(result) = launcher.phase {
                    GuestEndedNotice(
                        end: GuestRunEnd(
                            result: result,
                            requested: launcher.stopRequested,
                            memoryMiB: launcher.runMemoryMiB
                        ),
                        showBootMenu: result == 0 || result == -3
                            ? { launcher.showBootMenuAfterEnd() } : nil
                    )
                    .padding()
                } else if let warning = launcher.gpuBudgetWarning {
                    GPUBudgetWarningNotice(warning: warning) {
                        launcher.dismissGPUBudgetWarning()
                    }
                    .padding()
                } else if launcher.restarting {
                    GuestRestartingBadge()
                        .padding()
                        .frame(maxHeight: .infinity, alignment: .top)
                } else if let restart = backgroundSession.restart {
                    GuestRestartedNotice(restart: restart) {
                        backgroundSession.dismissRestartNotice()
                    }
                    .padding()
                    .frame(maxHeight: .infinity, alignment: .top)
                }
            }
            // In a window, iPadOS draws its window controls over the top-left
            // corner of the content, which would cover the guest's own top-left
            // (Android's status bar). Pushing the guest below them is the
            // system's job: it knows where the controls are for the window's
            // placement. A scene that covers the whole screen has none over
            // its content, and the system's corner offset can outlive the
            // window it described, so the offset applies only to a scene
            // smaller than the screen.
            .containerCornerOffset(
                SceneCoverage.cornerOffsetEdges(coversScreen: sceneCoversScreen),
                sizeToFit: true
            )
            floatingButtons
        }
        .overlay {
            if launcher.bootMenuVisible, launcher.phase == .idle {
                BootMenuView { filename in
                    launcher.approveBoot(filename: filename)
                }
            }
        }
        .overlay(alignment: .topLeading) {
            if launcher.phase == .running, !launcher.jitBadgeDismissed,
                launcher.jitState != .unknown
            {
                JitBadge(state: launcher.jitState) {
                    launcher.dismissJitBadge()
                }
                .padding()
            }
        }
        .sheet(isPresented: $switchMenuPresented) {
            BootMenuView(
                boot: { filename in
                    switchMenuPresented = false
                    launcher.requestSwitch(filename: filename)
                },
                runningFilename: launcher.runningGuestName,
                hibernateBoot: { filename in
                    switchMenuPresented = false
                    launcher.requestHibernateSwitch(filename: filename)
                }
            )
        }
        .alert(
            "Cannot switch guest",
            isPresented: Binding(
                get: { launcher.switchRefusal != nil },
                set: { if !$0 { launcher.dismissSwitchRefusal() } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(launcher.switchRefusal ?? "")
        }
        .confirmationDialog(
            "Shut down guest?",
            isPresented: $shutdownConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Shut Down", role: .destructive) {
                askShutdown()
            }
            Button("Force Stop Guest", role: .destructive) {
                forceStopGuest()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "The guest will be asked to power off. If it does not "
                    + "answer, force stop writes its storage back and "
                    + "stops it from the host, keeping its disk. "
                    + "Unsaved work in the guest may be lost either way."
            )
        }
        .alert(
            "Guest has not shut down",
            isPresented: $shutdownEscalationPresented
        ) {
            Button("Force Stop Guest", role: .destructive) {
                forceStopGuest()
            }
            Button("Keep Waiting") {
                watchShutdown()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "The guest did not answer the power key or the serial "
                    + "poweroff request. Force stop writes its storage "
                    + "back and stops it from the host, keeping its "
                    + "disk; unsaved work in the guest may be lost, "
                    + "and booting another guest may need a relaunch."
            )
        }
        .ignoresSafeArea(.keyboard)
        .overlay {
            // Over the guest and its controls: the guest is not running.
            if let pause = spacePause.pause {
                SpacePauseOverlay(
                    pause: pause,
                    resume: { spacePause.resume() },
                    shutDown: { spacePause.shutDown() },
                    checkAgain: { spacePause.checkAgain() }
                )
            }
        }
        .animation(
            .easeInOut(duration: 0.2), value: spacePause.pause != nil
        )
        .background {
            SceneCoverageReader { sceneCoversScreen = $0 }
        }
        .sheet(isPresented: $settingsPresented) {
            EmulatorSettingsView()
        }
        .sheet(isPresented: $snippetsPresented) {
            CommandSnippetsView(store: snippetStore) { command, run in
                insertSnippet(command, run: run)
            }
        }
        .onAppear {
            serialConsole.startObserving()
            launcher.displayCoveredChanged(guestViewMode != .framebuffer)
            let window = GuestPictureInPicture.shared
            window.wanted = {
                // A guest paused for space is not shown in a window.
                !GuestSpacePause.shared.holdsGuest
                    && EmulatorLauncher.shared.runningGuestName.map {
                        BackgroundSettings().mode(forGuest: $0)
                    } == .pictureInPicture
            }
            GuestPersistence.shared.startObserving(
                guest: { EmulatorLauncher.shared.runningGuestName },
                pictureInPicture: window
            )
        }
        .onDisappear {
            serialConsole.stopObserving()
            GuestPersistence.shared.stopObserving()
            GuestPictureInPicture.shared.guestRunningChanged(false)
            // The screen is going: the guest is asked to write its storage
            // back and is then stopped, off the main actor.
            EmulatorLauncher.shared.stop()
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: UIApplication.didBecomeActiveNotification
            )
        ) { _ in
            MicrophoneSetting.shared.refresh()
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: UserDefaults.didChangeNotification
            )
        ) { _ in
            GuestPictureInPicture.shared.refresh()
        }
        .onChange(of: spacePause.pause != nil) { _, paused in
            // The screen over the guest says why it is paused, and a sheet
            // or a keyboard would cover it.
            launcher.spacePauseChanged(paused)
            guard paused else { return }
            settingsPresented = false
            framebufferKeyboardVisible = false
            serialConsole.resignFirstResponder()
        }
        .onChange(of: guestViewMode) { _, mode in
            // The serial console covers the display: nothing the Pencil held
            // on it goes on, UIKit may not say that it ended, and a late
            // hover callback behind the console reaches nothing.
            launcher.displayCoveredChanged(mode != .framebuffer)
        }
        .onChange(of: launcher.phase) { _, phase in
            if phase != .running {
                shutdownWatch?.cancel()
                shutdownWatch = nil
                shutdownEscalationPresented = false
            }
            GuestPictureInPicture.shared.guestRunningChanged(phase == .running)
            // Nothing is left to type into, and the keyboard would cover
            // the notice.
            guard case .ended = phase else { return }
            framebufferKeyboardVisible = false
            serialConsole.resignFirstResponder()
        }
    }

    @ViewBuilder
    private var floatingButtons: some View {
        GlassEffectContainer(spacing: FloatingControlMetrics.spacing) {
            floatingButtonsContent
        }
    }

    private var floatingButtonsContent: some View {
        VStack(alignment: .trailing, spacing: FloatingControlMetrics.spacing) {
            settingsButton
            if launcher.phase == .running {
                switchGuestButton
                shutdownButton
            }
            displayModeButton
            keyboardButton
            snippetsButton
            specialKeysRow
        }
    }

    private var switchGuestButton: some View {
        floatingIconButton(
            systemName: "arrow.triangle.swap",
            accessibilityLabel: "Switch guest",
            identifier: "switchGuestButton"
        ) {
            switchMenuPresented = true
        }
    }

    /// Shutting down sits in the sidebar, not the special-keys tray:
    /// it is a guest lifecycle action like switching, and the tray
    /// hid it behind an expand tap. The confirmation guards against
    /// a fat-finger next to the other sidebar buttons; confirming
    /// presses the same power key (plus serial poweroff for guests
    /// with no acpid) the tray button used to.
    private var shutdownButton: some View {
        floatingIconButton(
            systemName: "power",
            accessibilityLabel: "Shut down guest",
            identifier: "sidebarShutdownButton"
        ) {
            shutdownConfirmationPresented = true
        }
    }

    private var displayModeButton: some View {
        floatingIconButton(
            systemName: guestViewMode == .framebuffer ? "terminal" : "display",
            accessibilityLabel: guestViewMode == .framebuffer
                ? "Show serial console"
                : "Show framebuffer",
            identifier: "displayModeButton",
            action: toggleGuestViewMode
        )
    }

    private var settingsButton: some View {
        floatingIconButton(
            systemName: "gearshape",
            accessibilityLabel: "Emulator settings",
            identifier: "settingsButton"
        ) {
            settingsPresented = true
        }
    }

    /// Whether the view on screen holds the keyboard.
    private var keyboardVisible: Bool {
        switch guestViewMode {
        case .framebuffer: framebufferKeyboardVisible
        case .serialConsole: serialConsole.isFocused
        }
    }

    private var keyboardButton: some View {
        floatingIconButton(
            systemName: keyboardVisible
                ? "keyboard.chevron.compact.down"
                : "keyboard",
            accessibilityLabel: keyboardVisible
                ? "Hide keyboard"
                : "Show keyboard",
            identifier: "keyboardButton",
            action: toggleKeyboard
        )
    }

    private var snippetsButton: some View {
        floatingIconButton(
            systemName: "list.bullet.rectangle",
            accessibilityLabel: "Command snippets",
            identifier: "snippetsButton"
        ) {
            snippetsPresented = true
        }
    }

    /// A snippet is typed into the serial console, so that is the view
    /// it lands in, with the keyboard up to finish or run it.
    private func insertSnippet(_ command: String, run: Bool) {
        guestViewMode = .serialConsole
        serialConsole.sendText(command, run: run)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            serialConsole.becomeFirstResponder()
        }
    }

    private var specialKeysRow: some View {
        HStack(spacing: FloatingControlMetrics.spacing) {
            if specialKeysExpanded {
                // Power lives in the sidebar now, not this tray.
                ForEach(
                    GuestSpecialKey.allCases.filter { $0 != .power }
                ) { key in
                    specialKeyButton(key)
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
            floatingIconButton(
                systemName: specialKeysExpanded
                    ? "chevron.right"
                    : "chevron.left",
                accessibilityLabel: specialKeysExpanded
                    ? "Hide special keys"
                    : "Show special keys",
                identifier: "specialKeysButton"
            ) {
                withAnimation {
                    specialKeysExpanded.toggle()
                }
            }
        }
    }

    private func specialKeyButton(_ key: GuestSpecialKey) -> some View {
        floatingIconButton(
            systemName: key.systemName,
            accessibilityLabel: key.accessibilityLabel,
            identifier: key.accessibilityIdentifier
        ) {
            key.press()
        }
    }

    @ViewBuilder
    private func floatingIconButton(
        systemName: String,
        accessibilityLabel: String,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            floatingIcon(systemName: systemName)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .glassEffectID(identifier, in: floatingButtonNamespace)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(identifier)
    }

    private func floatingIcon(systemName: String) -> some View {
        Image(systemName: systemName)
            .frame(
                width: FloatingControlMetrics.buttonSide,
                height: FloatingControlMetrics.buttonSide
            )
            .contentShape(Circle())
    }

    /// Raises or puts away the keyboard of the view on screen, so typed
    /// text reaches what the user is looking at.
    /// Asks the guest to power off (power key plus serial poweroff),
    /// then watches for a bounded time. A guest with no serial shell
    /// and a logind that never sees the power key -- a half-configured
    /// udev leaves the virtio keyboard untagged, so logind ignores it
    /// -- would otherwise leave killing the app as the only exit;
    /// the watch offers a host force stop instead.
    private func askShutdown() {
        GuestSpecialKey.power.press()
        watchShutdown()
    }

    private func watchShutdown() {
        shutdownWatch?.cancel()
        shutdownWatch = Task { @MainActor in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled, launcher.phase == .running else {
                return
            }
            shutdownEscalationPresented = true
        }
    }

    /// Stops the guest from the host: storage write-back first, then
    /// the runtime stop (`EmulatorLauncher.stop`), so the overlay
    /// survives and the app does not have to be killed. A host stop
    /// can leave the process unable to start another run, which the
    /// ended notice and a relaunch cover.
    private func forceStopGuest() {
        shutdownWatch?.cancel()
        shutdownWatch = nil
        KernariumLog.shared.record("force stop guest requested")
        launcher.stop()
    }

    private func toggleKeyboard() {
        switch guestViewMode {
        case .framebuffer:
            framebufferKeyboardVisible.toggle()
        case .serialConsole:
            if serialConsole.isFocused {
                serialConsole.resignFirstResponder()
            } else {
                serialConsole.becomeFirstResponder()
            }
        }
    }

    /// A mode switch puts the keyboard away: the view that held it is
    /// hidden, and no hidden view keeps keyboard focus.
    private func toggleGuestViewMode() {
        switch guestViewMode {
        case .framebuffer:
            framebufferKeyboardVisible = false
            guestViewMode = .serialConsole
        case .serialConsole:
            serialConsole.resignFirstResponder()
            guestViewMode = .framebuffer
        }
    }
}

enum GuestViewMode {
    case framebuffer
    case serialConsole

    static let defaultMode: Self = .framebuffer
}

/// How this launch's guest run ended, as the application reports it.
struct GuestRunEnd: Equatable {
    let result: Int32
    /// The application stopped the run, as Shut down on the screen over a
    /// guest paused for space does. An Android run the host stops returns an
    /// error status by contract, because only the guest's own power-off
    /// leaves a process another run may start in, and the person who asked for
    /// the stop did not meet an error.
    var requested = false
    /// The guest memory the run asked for, in MiB, where it is known.
    var memoryMiB: Int?

    /// -3 is a clean guest power-off on Linux guests: systemd reaches
    /// "Powering off" and the kernel halts, but the runtime surfaces
    /// the halt as -3 rather than 0 (device-verified switching
    /// Fedora to Alpine). Treat it as shut down, not an error.
    private var shutDown: Bool { result == 0 || result == -3 || requested }

    /// Whether the settings offer a size below the run's, so that choosing a
    /// smaller one can be done. A size not known is taken to be above them.
    private var canLowerMemory: Bool {
        guard let memoryMiB else { return true }
        return memoryMiB > EmulatorConfiguration.guestMemoryRangeMiB.lowerBound
    }

    /// The runtime stopped a guest that restarted itself again and again
    /// within seconds of booting. A guest that restarts once in a while is
    /// booted again by the runtime and never reaches this notice.
    var restartedInALoop: Bool {
        result == Int32(KERNARIUM_RUNTIME_RESULT_RESTART_LOOP)
    }

    /// The host would not map the guest's memory: nothing started, and a
    /// smaller size does.
    var hostRefusedMemory: Bool {
        result == Int32(KERNARIUM_RUNTIME_RESULT_MEMORY_REFUSED) && !requested
    }

    var title: String {
        if hostRefusedMemory { return "The virtual machine can\u{2019}t start" }
        if restartedInALoop { return "Guest kept restarting" }
        return shutDown ? "Guest shut down" : "Guest stopped with an error"
    }

    var message: String {
        let relaunch = "Relaunch Kernarium to start it again."
        if hostRefusedMemory {
            let cause = "This device couldn\u{2019}t give it the memory it " + "asked for. "
            return canLowerMemory
                ? cause + "Choose a smaller size in Emulator settings, then " + "relaunch Kernarium."
                : cause + relaunch
        }
        if restartedInALoop {
            return "Kernarium stopped booting it. Relaunch Kernarium to try " + "again."
        }
        return shutDown
            ? "Choose a guest from the boot menu to start again."
            : "The runtime returned \(result). \(relaunch)"
    }

    var systemName: String {
        if hostRefusedMemory { return "memorychip" }
        if restartedInALoop { return "arrow.trianglehead.2.clockwise.rotate.90" }
        return shutDown ? "power" : "exclamationmark.triangle"
    }
}

/// Shown over the guest views once the run has ended. The guest's last frame
/// and console stay readable behind it, and the floating controls still
/// switch between them.
private struct GuestEndedNotice: View {
    let end: GuestRunEnd
    /// Offered after a clean power-off, when another guest of the loaded
    /// flavour may start in this process.
    var showBootMenu: (() -> Void)?

    var body: some View {
        VStack(spacing: 12) {
            GuestNoticeCard(
                systemName: end.systemName,
                title: end.title,
                message: end.message
            )
            if let showBootMenu {
                Button("Boot menu") { showBootMenu() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("guestEndedBootMenuButton")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("guestEndedNotice")
    }
}

/// Shown over the guest views when the selected root filesystem is not in
/// Documents, as on a first launch before any image has been added. Nothing
/// started; adding an image and relaunching is what starts it.
private struct MissingRootfsNotice: View {
    let filename: String

    var body: some View {
        GuestNoticeCard(
            systemName: "externaldrive.badge.exclamationmark",
            title: "No boot image yet",
            message: MissingRootfsText.message(filename: filename),
            messageStyle: .primary
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("missingRootfsNotice")
    }
}

/// What the notice for a missing root filesystem says: which file is
/// missing, and how to give Kernarium one.
enum MissingRootfsText {
    static func message(filename: String) -> String {
        "Kernarium is set to boot \(filename), but that file is not in "
            + "its Documents folder. Copy an .ext4, .erofs or .squashfs "
            + "image, a .tar, .tar.gz or .tar.xz rootfs, or a .docker.tar, "
            + ".docker.tar.gz or .docker.tar.xz archive into Documents with "
            + "the Files app, or convert an ISO, qcow2, raw or .xz disk "
            + "image, or a tar or Docker archive, in Settings "
            + "\u{203A} Storage, select it as the root filesystem, and "
            + "relaunch Kernarium."
    }
}

/// Shown over the guest views when the memory the settings or the launch state
/// is a size the runtime refuses. Nothing started. The settings never offer
/// such a size, so only a launch's environment, or a size stored before the
/// host's limit shrank, brings it.
private struct MemoryRefusalNotice: View {
    let reason: String
    /// Whether the settings offer a size to choose: false where the process
    /// has no room for any virtual machine.
    let sizesOffered: Bool

    var body: some View {
        GuestNoticeCard(
            systemName: "memorychip",
            title: "The virtual machine can\u{2019}t start",
            message: MemoryRefusalText.message(
                reason: reason, sizesOffered: sizesOffered),
            messageStyle: .primary
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("memoryRefusalNotice")
    }
}

/// What the notice for a refused size says: the reason, and where the settings
/// offer a size, to choose another and relaunch. Where none is offered the
/// reason stands alone.
enum MemoryRefusalText {
    static func message(reason: String, sizesOffered: Bool) -> String {
        sizesOffered
            ? reason + ". Choose another size in Emulator settings and " + "relaunch Kernarium."
            : reason + "."
    }
}

/// Shown over the guest views when the device has too little free space for
/// the guest to start. Nothing started; Check again tries once more.
private struct StartShortageNotice: View {
    let shortage: StartSpace
    let checkAgain: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            GuestNoticeCard(
                systemName: "externaldrive.badge.exclamationmark",
                title: StartSpace.title,
                message: shortage.message(device: EmulatorLauncher.deviceName)
                    + " " + shortage.advice(device: EmulatorLauncher.deviceName),
                messageStyle: .primary
            )
            Button("Check again", action: checkAgain)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("startShortageCheckAgainButton")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("startShortageNotice")
    }
}

/// Shown over the guest views while a guest that restarted itself boots
/// again. It takes no input and goes by itself when the new guest's console
/// answers.
private struct GuestRestartingBadge: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
            Text("Restarting")
                .font(.subheadline)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("guestRestartingBadge")
    }
}

/// The warning shown at launch when the application's memory limit leaves the
/// host GPU less than its 352 MiB floor once the guest, the gadget cache and
/// the launch's allowances are counted. The guest boots anyway, with the
/// floor, and the system is likely to end the application.
struct GPUBudgetWarning: Equatable {
    let limitMiB: Int
    let guestMemoryMiB: Int
    let availableMiB: Int
    let floorMiB: Int

    /// Nil unless the runtime found the budget short of its floor.
    init?(plan: kernarium_runtime_gpu_budget) {
        guard plan.short_of_floor != 0 else { return nil }
        func mebibytes(_ bytes: UInt64) -> Int {
            Int(clamping: bytes / (1 << 20))
        }
        limitMiB = mebibytes(plan.process_limit_bytes)
        guestMemoryMiB = mebibytes(plan.guest_memory_bytes)
        availableMiB = mebibytes(plan.available_bytes)
        // The runtime gives the GPU the floor when the limit leaves less.
        floorMiB = mebibytes(plan.budget_bytes)
    }

    var title: String { "Memory may run short" }

    var message: String {
        "iOS lets Kernarium use \(limitMiB) MiB. After the guest\u{2019}s "
            + "\(guestMemoryMiB) MiB and the emulator, only \(availableMiB) "
            + "MiB is left for graphics, which take at least \(floorMiB) MiB, "
            + "so iOS may end Kernarium. Give the guest less memory in " + "Emulator settings."
    }

    var systemName: String { "exclamationmark.triangle" }
}

/// Shown over the guest views from the launch until dismissed. The guest boots
/// behind it.
private struct GPUBudgetWarningNotice: View {
    let warning: GPUBudgetWarning
    let dismiss: () -> Void

    var body: some View {
        Button(action: dismiss) {
            GuestNoticeCard(
                systemName: warning.systemName,
                title: warning.title,
                message: warning.message,
                messageStyle: .primary,
                footer: "Tap to dismiss"
            )
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("gpuBudgetWarningNotice")
    }
}

/// Shown over the guest views when the previous launch ended in the
/// background and this launch's guest booted again. It stays until dismissed:
/// the guest's boot is under way behind it, and what was running before is
/// gone.
private struct GuestRestartedNotice: View {
    let restart: GuestRestart
    let dismiss: () -> Void

    var body: some View {
        Button(action: dismiss) {
            GuestNoticeCard(
                systemName: restart.systemName,
                title: restart.title,
                message: restart.message,
                messageStyle: .primary,
                footer: "Tap to dismiss"
            )
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("guestRestartedNotice")
    }
}

/// The card both notices share: an icon, a headline and a message, with an
/// optional line beneath.
private struct GuestNoticeCard: View {
    let systemName: String
    let title: String
    let message: String
    var messageStyle = HierarchicalShapeStyle.secondary
    var footer: String?

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemName)
                .font(.title)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(messageStyle)
                .multilineTextAlignment(.center)
            if let footer {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(20)
        .frame(maxWidth: 320)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }
}

enum FloatingControlMetrics {
    static let buttonSide: CGFloat = 32
    static let spacing: CGFloat = 8
}

enum GuestSpecialKey: RawRepresentable, CaseIterable, Identifiable {
    case power, volumeUp, volumeDown, escape, tab, home

    init?(rawValue: UInt16) {
        guard let key = Self.allCases.first(where: { $0.rawValue == rawValue }) else { return nil }
        self = key
    }

    var rawValue: UInt16 {
        switch self {
        case .power: LinuxKeyCode.power
        case .volumeUp: LinuxKeyCode.volumeUp
        case .volumeDown: LinuxKeyCode.volumeDown
        case .escape: 1
        case .tab: 15
        case .home: 102
        }
    }

    var id: Self { self }
    var code: UInt16 { rawValue }

    /// Presses and releases the key.
    func press() {
        kernarium_runtime_loader_send_key(code, 1)
        kernarium_runtime_loader_send_key(code, 0)
        if self == .power {
            // Alpine/busybox has no acpid and ignores the power key.
            SerialConsoleController.sendToGuest(Data("\npoweroff\n".utf8))
        }
    }

    var systemName: String {
        switch self {
        case .power: "power"
        case .volumeUp: "speaker.wave.3"
        case .volumeDown: "speaker.wave.1"
        case .escape: "escape"
        case .tab: "arrow.right.to.line"
        case .home: "house"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .power: "Power"
        case .volumeUp: "Volume up"
        case .volumeDown: "Volume down"
        case .escape: "Escape"
        case .tab: "Tab"
        case .home: "Home"
        }
    }

    var accessibilityIdentifier: String {
        switch self {
        case .power: "guestPowerButton"
        case .volumeUp: "guestVolumeUpButton"
        case .volumeDown: "guestVolumeDownButton"
        case .escape: "guestEscapeButton"
        case .tab: "guestTabButton"
        case .home: "guestHomeButton"
        }
    }
}

/// The writable disk under a plain image. One per image, beside it in
/// Documents, and persistent: it is never deleted, a larger requested size
/// grows it in place, and a smaller one keeps the existing size, since
/// shrinking would destroy guest state.
enum OverlayDisk {
    static let legacyFilename = "kernarium-overlay.ext4"
    static let suffix = ".overlay.ext4"

    static func filename(forRootfs rootfsFilename: String) -> String {
        // Full double suffix for archive guests (`fedora.tar.xz` ->
        // `fedora.overlay.ext4`); plain images are unchanged.
        RootfsImage.guestBaseName(forFilename: rootfsFilename) + suffix
    }

    static func isOverlayFilename(_ filename: String) -> Bool {
        filename == legacyFilename || filename.hasSuffix(suffix)
    }

    static func byteCount(forSizeGiB sizeGiB: Int) throws -> UInt64 {
        guard EmulatorConfiguration.overlaySizeRangeGiB.contains(sizeGiB) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        return UInt64(sizeGiB) * 1024 * 1024 * 1024
    }

    static func ensure(
        sizeGiB: Int,
        rootfsFilename: String,
        in directory: URL = RootfsImage.documentsDirectory
    ) throws -> URL {
        let manager = FileManager.default
        let disk = directory.appendingPathComponent(
            filename(forRootfs: rootfsFilename)
        )
        let requestedByteCount = try byteCount(forSizeGiB: sizeGiB)
        if !manager.fileExists(atPath: disk.path) {
            guard manager.createFile(atPath: disk.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let currentByteCount =
            (try? manager.attributesOfItem(atPath: disk.path))?[.size]
            .flatMap { ($0 as? NSNumber)?.uint64Value } ?? 0
        if currentByteCount < requestedByteCount {
            let handle = try FileHandle(forWritingTo: disk)
            defer { try? handle.close() }
            try handle.truncate(atOffset: requestedByteCount)
            try handle.synchronize()
        }
        return disk
    }
}

enum ThermalSamplePhase: String {
    case start
    case change
    case finish
}

enum ThermalStateReport {
    static func name(for state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal:
            return "nominal"
        case .fair:
            return "fair"
        case .serious:
            return "serious"
        case .critical:
            return "critical"
        @unknown default:
            return "unknown"
        }
    }

    static func line(
        phase: ThermalSamplePhase,
        state: ProcessInfo.ThermalState,
        uptime: TimeInterval
    ) -> String {
        let uptimeText = String(
            format: "%.3f",
            locale: Locale(identifier: "en_US_POSIX"),
            uptime
        )
        return "Kernarium thermal state: phase=\(phase.rawValue) " + "state=\(name(for: state)) uptime=\(uptimeText)"
    }
}

/// The paths one boot needs, in the order the boot request declares them.
/// They are held as Swift strings and only become C pointers for the duration
/// of the run, which spans the entire guest lifetime.
private struct PreparedBoot: Sendable {
    private let paths: [String?]
    let androidBootMode: AndroidBootMode
    /// The data disk's capacity: the runtime creates a missing disk this size
    /// and grows a smaller one to it. 0 leaves an existing disk alone.
    let androidDataGiB: UInt32

    init(rootfs: URL, overlay: URL) {
        paths = [rootfs.path, overlay.path, nil, nil]
        androidBootMode = .automatic
        androidDataGiB = 0
    }

    init(
        bundle: GuestBundle,
        androidBootMode: AndroidBootMode,
        androidDataGiB: UInt32
    ) {
        paths = [
            nil,
            nil,
            bundle.dataDisk.path,
            bundle.url.path,
        ]
        self.androidBootMode = androidBootMode
        self.androidDataGiB = androidDataGiB
    }

    func withCPaths<Result>(
        _ body: ([UnsafePointer<CChar>?]) -> Result
    ) -> Result {
        let buffers = paths.map { path in
            path.map { ContiguousArray($0.utf8CString) }
        }
        var pointers = [UnsafePointer<CChar>?](
            repeating: nil, count: buffers.count
        )
        func bind(_ index: Int) -> Result {
            guard index < buffers.count else { return body(pointers) }
            guard let buffer = buffers[index] else { return bind(index + 1) }
            return buffer.withUnsafeBufferPointer { raw in
                pointers[index] = raw.baseAddress
                defer { pointers[index] = nil }
                return bind(index + 1)
            }
        }
        return bind(0)
    }
}

/// A, E_rest and S of the host GPU's budget, in MiB, as a launch states them.
struct GPUBudgetParameters: Equatable {
    var applicationMiB: UInt32 = 0
    var engineMiB: UInt32 = 0
    var headroomMiB: UInt32 = 0

    init(configuration: EmulatorConfiguration) {
        applicationMiB = UInt32(clamping: configuration.gpuBudgetApplicationMiB)
        engineMiB = UInt32(clamping: configuration.gpuBudgetEngineMiB)
        headroomMiB = UInt32(clamping: configuration.gpuBudgetHeadroomMiB)
    }
}

private func runGuest(
    view: GuestMetalView,
    boot: PreparedBoot,
    width: UInt32,
    height: UInt32,
    dotsPerInch: UInt32,
    guestMemoryMiB: UInt32,
    vCPUCount: UInt32,
    autoResizeGuest: Bool,
    gpuBudget: GPUBudgetParameters,
    stylus: Bool,
    engineStatement: UInt32
) -> Int32 {
    boot.withCPaths { paths in
        var request = kernarium_runtime_boot()
        request.struct_size = UInt32(MemoryLayout<kernarium_runtime_boot>.size)
        request.width = width
        request.height = height
        request.dots_per_inch = dotsPerInch
        request.guest_memory_mib = guestMemoryMiB
        request.guest_processor_count = vCPUCount
        request.android_boot_mode = boot.androidBootMode.rawValue
        request.auto_resize_guest = autoResizeGuest ? 1 : 0
        // The guest's stylus, on an iPad, which can have an Apple Pencil.
        request.stylus = stylus ? 1 : 0
        request.gpu_budget_application_mib = gpuBudget.applicationMiB
        request.gpu_budget_engine_mib = gpuBudget.engineMiB
        request.gpu_budget_headroom_mib = gpuBudget.headroomMiB
        request.rootfs_path = paths[0]
        request.overlay_path = paths[1]
        request.android_data_disk_path = paths[2]
        request.android_release_path = paths[3]
        request.android_data_gib = boot.androidDataGiB
        // 1 = JIT when prepared, 2 = gadgets (KERNARIUM_RUNTIME_ENGINE_);
        // 0 would leave the engine to the environment, which resolves
        // to gadgets even when JIT memory is ready.
        request.use_jit = engineStatement
        return withUnsafePointer(to: &request) { pointer in
            kernarium_runtime_loader_run(view, pointer)
        }
    }
}

/// Where this launch's guest is. A launch makes one run, and the runtime boots
/// a guest that restarts itself again inside it, so the phase stays `running`
/// across restarts. Once the run returns the guest is over: it powered off, was
/// stopped, failed, or kept restarting, and the application can only ask to be
/// relaunched.
enum GuestRunPhase: Equatable {
    /// No run has started. A failure before the run begins, such as a
    /// missing rootfs, leaves the launch here, and a later layout retries.
    case idle
    case running
    /// The run returned `result`; nothing starts another in this process.
    case ended(result: Int32)
}

@MainActor
final class EmulatorLauncher: ObservableObject, SpaceRun {
    static let shared: EmulatorLauncher = EmulatorLauncher(
        configuration: .load(), space: { GuestSpacePause.shared }
    )

    private(set) var configuration: EmulatorConfiguration
    /// The boot menu covers the guest until a guest is chosen, unless the
    /// remembered guest boots automatically or automation named one.
    @Published private(set) var bootMenuVisible: Bool
    @Published private(set) var phase = GuestRunPhase.idle
    /// Whether the guest is between two boots.
    @Published private(set) var restarting = false
    /// Set at launch when the application's memory limit leaves the host GPU
    /// less than its floor; the guest boots regardless.
    @Published private(set) var gpuBudgetWarning: GPUBudgetWarning?
    /// Set while the device has too little free space for the guest to start.
    /// Nothing started: the guest starts once there is room and the person
    /// asks again.
    @Published private(set) var startShortage: StartSpace?
    /// Set when the memory this launch states is a size the runtime refuses
    /// (`MemoryRefusal`): nothing started, and a relaunch is what starts it.
    @Published private(set) var memoryRefusal: String?
    /// Set when the selected root filesystem is not in Documents: nothing
    /// started, and adding an image and relaunching is what starts it.
    @Published private(set) var missingRootfs: String?
    private var restartIndicator = GuestRestartIndicator()
    /// The name the running guest's own settings are stored under.
    private(set) var runningGuestName: String?
    /// The runtime flavour this process has loaded, if any. The loader
    /// latches one flavour for the process, so a switch across flavours
    /// cannot be served without relaunching.
    private(set) var loadedFlavor: GuestFlavor?
    /// A guest to boot as soon as the running one has powered off cleanly.
    private var pendingSwitchFilename: String?
    /// A hibernate-swap in flight (`HibernateSwap.swift`): the running
    /// guest is quiesced and its storage confirmed settled before it is
    /// asked to power off and the chosen guest boots.
    private var pendingHibernateSwap: PendingHibernateSwap?
    /// The last completed hibernate-swap, for its measured legs.
    @Published private(set) var lastHibernateSwap =
        HibernateSwapStore.load()
    @Published private(set) var switchRefusal: String?
    /// The engine the current run got, as `GuestJitState` says. A run
    /// that fell back to gadgets shows the warning badge until tapped.
    @Published private(set) var jitState = GuestJitState.unknown
    @Published private(set) var jitBadgeDismissed = false
    /// The view and geometry of the last start, for starting the next
    /// guest without waiting for a layout.
    private var lastStart: (GuestMetalView, GuestDisplayGeometry)?
    private(set) var runningGuestIsAndroid = false
    /// The application asked the run to stop, which is how a run the person
    /// ended ends.
    private(set) var stopRequested = false
    /// The guest memory the run in hand asked for, in MiB.
    private(set) var runMemoryMiB: Int?
    private var thermalObserver: NSObjectProtocol?
    /// The host's stop of the run in hand, from when it begins until its
    /// thread has returned (`RunStop`).
    private var runStop: RunStop?
    /// Delivers a host stop to the runtime: the guest's write-back, then the
    /// stop, off the main actor (`GuestPersistence.deliverStop`). The unit
    /// tests' launchers bring their own delivery, or the runtime's two calls
    /// it makes.
    private let deliverStop: @MainActor (RunStop) -> Void
    /// The view and geometry of a start the free space refused, for asking
    /// again.
    private var refusedStart: (GuestMetalView, GuestDisplayGeometry)?
    private let freeSpace: @Sendable () -> UInt64
    /// What pauses the guest when the device runs short of space while it
    /// runs; the unit tests' launchers have none.
    private let space: (() -> GuestSpacePause)?
    /// The guest's stylus, on an iPad: the display's Apple Pencil reaches it
    /// from boot, and nothing else does.
    let stylus: GuestStylusState?
    /// The guest is paused for space, so no Pencil reaches it.
    private var stylusPausedForSpace = false
    /// The serial console is in front of the display, which takes no Pencil.
    private var displayCovered = false
    /// The application is the active one: from its resigning to its next
    /// activation no Pencil begins, whatever UIKit still says of a hover.
    private var applicationActive: Bool
    private let session: BackgroundSession
    private var stylusObservers: [NSObjectProtocol] = []

    /// Kernarium's one switch: native, or one guest pixel to a point.
    var displayScale: GuestDisplayScale { configuration.retinaMode ? .native : .points }

    /// The unit tests make launchers of their own.
    init(
        configuration: EmulatorConfiguration,
        freeSpace: @escaping @Sendable () -> UInt64 = {
            SpaceHarness.current.freeSpace()
        },
        space: (() -> GuestSpacePause)? = nil,
        deliverStop: (@MainActor (RunStop) -> Void)? = nil,
        stopRuntime: GuestStopDelivery.Runtime = .loader,
        hasStylusDevice: Bool? = nil,
        applicationActive: Bool? = nil,
        session: BackgroundSession? = nil
    ) {
        var configuration = configuration
        if let autoBoot = GuestSettings.autoBootFilename(),
            RootfsImage.selection(named: autoBoot) != nil
        {
            configuration.rootfsFilename = autoBoot
            bootMenuVisible = false
        } else {
            bootMenuVisible = !configuration.autoBootLast
                && ProcessInfo.processInfo.environment[RootfsImage.environmentKey] == nil
        }
        self.configuration = configuration
        // An iPad's own Apple Pencil, and not the iPad app on a Mac or on a
        // Vision Pro (`GuestApplicationHost.hasStylusDevice`).
        stylus =
            (hasStylusDevice ?? GuestApplicationHost.systemHasStylusDevice)
            ? GuestStylusState.forRuntime() : nil
        self.applicationActive = applicationActive ?? (UIApplication.shared.applicationState == .active)
        self.session = session ?? .shared
        // Nothing reaches the guest's stylus before a run is in front.
        stylus?.isActive = false
        self.freeSpace = freeSpace
        self.space = space
        self.deliverStop =
            deliverStop ?? {
                GuestPersistence.shared.deliverStop($0, runtime: stopRuntime)
            }
        observeStylusConditions()
    }

    /// What the Pencil's terms follow: the application's activation and the
    /// resume of a quiesced guest.
    private func observeStylusConditions() {
        guard stylus != nil else { return }
        stylusObservers = [
            (UIApplication.willResignActiveNotification, false),
            (UIApplication.didBecomeActiveNotification, true),
        ].map { name, active in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.applicationActiveChanged(active) }
            }
        }
        session.resumeDidChange = { [weak self] in self?.updateStylus() }
    }

    // MARK: SpaceRun

    var isActive: Bool { phase == .running && !restarting }

    var guestName: String { runningGuestIsAndroid ? "Android" : "Linux" }

    /// Chooses the guest to boot from the boot menu: it becomes the
    /// remembered guest, and the next layout starts it.
    func approveBoot(filename: String) {
        guard RootfsImage.validatedFilename(filename) != nil else {
            switchRefusal = "\(filename) is not a bootable guest name."
            return
        }
        if let loadedFlavor,
            let selection = RootfsImage.selection(named: filename),
            selection.flavor != loadedFlavor
        {
            switchRefusal = crossFlavorMessage
            return
        }
        configuration.rootfsFilename = filename
        var guestSettings = GuestSettings.load(filename: filename)
        guestSettings.lastBootedAt = Date()
        guestSettings.save(filename: filename)
        configuration = guestSettings.applied(to: configuration)
        configuration.save()
        missingRootfs = nil
        bootMenuVisible = false
        // After a clean power-off no layout may come to start the next
        // guest; the last start's view and geometry serve again. At
        // launch lastStart is nil and layout starts it as before.
        if phase == .idle, let (view, geometry) = lastStart {
            start(view: view, geometry: geometry)
        }
    }

    private var crossFlavorMessage: String {
        "Android and Linux guests use different runtimes, and this "
            + "process has already loaded one. Relaunch Kernarium to "
            + "boot the other kind."
    }

    func dismissSwitchRefusal() { switchRefusal = nil }

    func dismissJitBadge() { jitBadgeDismissed = true }

    /// The worker thread's JIT preparation answer, published for the
    /// badge. A fresh run shows its badge again.
    func jitPrepared(answer: Int32) {
        jitState = GuestJitState(prepareAnswer: answer)
        jitBadgeDismissed = false
        KernariumLog.shared.record("JIT \(jitState.title)")
    }

    /// Switches to another guest without relaunching: the running guest
    /// is asked to power off (power key, so it shuts down cleanly), and
    /// the chosen guest boots when the run returns success. A host stop
    /// would leave the process unusable for another run, so it is never
    /// used here. Cross-flavour switches are refused: the loader latches
    /// one runtime flavour per process.
    func requestSwitch(filename: String) {
        guard validateSwitch(filename: filename) else { return }
        pendingHibernateSwap = nil
        pendingSwitchFilename = filename
        askGuestToPowerOff()
    }

    /// Hibernate-swap to another guest: quiesce the running guest first
    /// (writeback, suspend, RAM hibernation on device) and switch only
    /// when its storage is confirmed settled, recording how long each
    /// leg took. The hibernated RAM belongs to the live run, so the
    /// guest is resumed to power off cleanly; what survives is its disk
    /// state, not a resident second guest. A quiesce that does not
    /// settle refuses the swap and leaves the guest running.
    func requestHibernateSwitch(filename: String) {
        guard validateSwitch(filename: filename),
            PendingHibernateSwap.isValidPair(
                from: runningGuestName, to: filename
            ),
            let from = runningGuestName
        else { return }
        let pending = PendingHibernateSwap(
            fromFilename: from, toFilename: filename, startedAt: Date()
        )
        pendingHibernateSwap = pending
        GuestPersistence.shared.hibernateForSwap { [weak self] settle, elapsed in
            guard let self, self.pendingHibernateSwap == pending else {
                return
            }
            guard settle.isSettled, settle.suspension == .suspended else {
                self.pendingHibernateSwap = nil
                self.switchRefusal =
                    "Hibernate-swap stopped before switching: "
                    + settle.logLine(reason: "hibernate-swap")
                    + ". The guest is still running."
                return
            }
            var pending = pending
            pending.hibernateSeconds = elapsed
            pending.powerOffStartedAt = Date()
            self.pendingHibernateSwap = pending
            self.pendingSwitchFilename = filename
            self.askGuestToPowerOff()
        }
    }

    /// Whether a switch to `filename` may be asked for at all, saying
    /// why not where the person can see it.
    private func validateSwitch(filename: String) -> Bool {
        // One switch at a time: a second ask while the first guest is
        // still powering off would send it another power key and serial
        // poweroff, and overwrite the guest it was switching to. A
        // fallback-init (docker) guest re-entered its shutdown on the
        // second ask and crashed instead of switching.
        guard phase == .running, filename != runningGuestName,
            pendingSwitchFilename == nil, pendingHibernateSwap == nil
        else {
            return false
        }
        guard let selection = RootfsImage.selection(named: filename) else {
            switchRefusal = "\(filename) is not in Documents."
            return false
        }
        guard selection.flavor == loadedFlavor else {
            switchRefusal = crossFlavorMessage
            return false
        }
        return true
    }

    private func askGuestToPowerOff() {
        GuestSpecialKey.power.press()
        // Serial-console guests (Alpine/busybox init, no acpid) ignore
        // the power key entirely, so also ask the shell directly.
        // GUI guests with no shell on ttyS0 simply never read it.
        SerialConsoleController.sendToGuest(Data("\npoweroff\n".utf8))
    }

    /// After a manual clean power-off, offers the boot menu again; picking
    /// a guest starts it in this process.
    func showBootMenuAfterEnd() {
        guard case .ended = phase else { return }
        phase = .idle
        stopRequested = false
        bootMenuVisible = true
    }

    fileprivate func start(
        view: GuestMetalView,
        geometry: GuestDisplayGeometry
    ) {
        guard phase == .idle, !bootMenuVisible else { return }
        lastStart = (view, geometry)
        guard
            let rootfsFilename = RootfsImage.selectedFilename(
                configuredFilename: configuration.rootfsFilename
            )
        else {
            KernariumLog.shared.record("invalid rootfs filename")
            return
        }
        guard let selection = RootfsImage.selection(named: rootfsFilename) else {
            // Every layout of the guest view asks to start while the run is
            // idle, so a missing image is said, and published, once.
            if missingRootfs == nil {
                KernariumLog.shared.record("Documents/\(rootfsFilename) is missing")
                missingRootfs = rootfsFilename
            }
            return
        }
        if missingRootfs != nil { missingRootfs = nil }
        // The runtime refuses a size this host does not admit; the settings
        // never offer one, so this says why rather than end on its bare result.
        guard
            kernarium_runtime_loader_guest_memory_admitted(
                UInt32(clamping: configuration.guestMemoryMiB)
            ) != 0
        else {
            // Every layout of the guest view asks to start while the run is
            // idle, so a refusal is said, and published, once.
            if memoryRefusal == nil {
                let reason = MemoryRefusal.reason(
                    memoryMiB: configuration.guestMemoryMiB,
                    ceilingMiB: EmulatorConfiguration.guestMemoryCeilingMiB
                )
                KernariumLog.shared.record("cannot start the guest: \(reason)")
                memoryRefusal = reason
            }
            return
        }
        if let shortage = Self.startShortage(
            for: selection, freeBytes: freeSpace()
        ) {
            // Every layout of the guest view asks to start while the run is
            // idle, so a refusal is said, and published, once.
            if startShortage == nil {
                print(
                    "Kernarium: not enough free space to start: " + "\(shortage.message(device: Self.deviceName))"
                )
            }
            refusedStart = (view, geometry)
            if startShortage != shortage { startShortage = shortage }
            return
        }
        refusedStart = nil
        if startShortage != nil { startShortage = nil }
        runningGuestName = rootfsFilename
        KernariumLog.shared.record("booting \(rootfsFilename)")
        runningGuestIsAndroid = selection.flavor == .android
        // The loader latches one flavour per process; selecting the
        // same flavour again after a clean power-off fails, which
        // sent the boot menu in a loop. Only select on first boot.
        guard
            loadedFlavor == selection.flavor
                || kernarium_runtime_loader_select(
                    selection.flavor.rawValue
                ) == 0
        else {
            KernariumLog.shared.record("cannot load the runtime for \(rootfsFilename)")
            switchRefusal =
                "The runtime for \(rootfsFilename) could not load. "
                + "Relaunch Kernarium to boot it."
            bootMenuVisible = true
            return
        }
        loadedFlavor = selection.flavor
        // A guest that restarts itself is booted again inside the run; the
        // runtime says when, so the application can show it and apply what
        // belongs to a kernel to the new one.
        // The loader delivers each event on the main queue.
        kernarium_runtime_loader_set_restart_handler {
            @Sendable event, restartCount in
            guard
                let restart = GuestRestartEvent(
                    event: event, restartCount: restartCount
                )
            else { return }
            MainActor.assumeIsolated {
                EmulatorLauncher.shared.guestRestarted(restart)
            }
        }
        // A Microphone setting the user turned on earlier follows the guest;
        // a setting that is off leaves the microphone alone.
        MicrophoneSetting.shared.restoreForGuest()
        let boot: PreparedBoot
        switch selection {
        case let .image(rootfs, _):
            guard let prepared = prepareImageBoot(rootfs: rootfs) else {
                switchRefusal =
                    "Could not prepare \(rootfsFilename) (overlay disk). "
                    + "Check free space and try again."
                bootMenuVisible = true
                return
            }
            boot = prepared
        case let .bundle(bundle):
            guard let prepared = prepareBundleBoot(bundle: bundle) else {
                switchRefusal = "\(rootfsFilename) is not writable."
                bootMenuVisible = true
                return
            }
            boot = prepared
        }
        // The budget the runtime will give the host GPU is evaluated before
        // the guest boots, so a launch that cannot afford it says so while it
        // starts; it is not refused.
        let gpuBudget = GPUBudgetParameters(configuration: configuration)
        var plan = kernarium_runtime_gpu_budget()
        plan.struct_size = UInt32(
            MemoryLayout<kernarium_runtime_gpu_budget>.size
        )
        if kernarium_runtime_loader_plan_gpu_budget(
            UInt32(configuration.guestMemoryMiB),
            UInt32(configuration.vCPUCount),
            gpuBudget.applicationMiB,
            gpuBudget.engineMiB,
            gpuBudget.headroomMiB,
            &plan
        ) == 0 {
            gpuBudgetWarning = GPUBudgetWarning(plan: plan)
        }
        runMemoryMiB = configuration.guestMemoryMiB
        let stop = runBegan()
        let size = GuestInputCoordinateSpace.boundedDisplaySize(
            geometry.pixelSize
        )
        let width = UInt32(size.width.rounded(.down))
        let height = UInt32(size.height.rounded(.down))
        view.setGuestDisplay(width: width, height: height)
        UIApplication.shared.isIdleTimerDisabled = true
        let guestMemoryMiB = UInt32(configuration.guestMemoryMiB)
        let vCPUCount = UInt32(configuration.vCPUCount)
        let dotsPerInch = geometry.dotsPerInch
        let autoResizeGuest = configuration.autoResizeGuest
        let stylusRequested = stylus != nil
        // The run occupies its thread for the guest's whole life and the GPU
        // service reaches the main queue while it starts, so it must not be the
        // main thread. Own the thread outright rather than depending on where a
        // task happens to be scheduled, and keep it off the cooperative pool it
        // would otherwise block for hours. It inherits the main thread's
        // SIGALRM block, which the runtime then reasserts for itself.
        let worker = Thread {
            let result = Self.runThread(stop) {
                // Ask for the JIT before the run: a debugger the person
                // attached (StikDebug / LiveContainer Launch with JIT)
                // prepares executable memory here, off the main thread.
                // Stating no engine resolved to gadgets every time, so
                // the answer decides the engine the request states. A
                // launch that stated gadgets keeps them.
                let engineStatement: UInt32
                if ProcessInfo.processInfo.environment[
                    "KERNARIUM_EXECUTION_ENGINE"
                ] == "gadgets" {
                    engineStatement = 2
                    Task { @MainActor in
                        EmulatorLauncher.shared.jitPrepared(answer: 5)
                    }
                } else {
                    let answer = kernarium_runtime_loader_prepare_jit(
                        1, guestMemoryMiB, vCPUCount
                    )
                    engineStatement = answer == 0 ? 1 : 2
                    Task { @MainActor in
                        EmulatorLauncher.shared.jitPrepared(answer: answer)
                    }
                }
                return runGuest(
                    view: view,
                    boot: boot,
                    width: width,
                    height: height,
                    dotsPerInch: dotsPerInch,
                    guestMemoryMiB: guestMemoryMiB,
                    vCPUCount: vCPUCount,
                    autoResizeGuest: autoResizeGuest,
                    gpuBudget: gpuBudget,
                    stylus: stylusRequested,
                    engineStatement: engineStatement
                )
            }
            Task { @MainActor in
                EmulatorLauncher.shared.finished(result: result)
            }
        }
        worker.name = "uml-launcher"
        worker.start()
    }

    /// The run begins: the guest is running as far as the application can
    /// say, and its thread is about to start. Returns the latch of the host's
    /// stop that the thread keeps (`runThread`).
    func runBegan() -> RunStop {
        phase = .running
        stylus?.runBegan()
        updateStylus()
        let stop = RunStop()
        runStop = stop
        space?().runStarted()
        startThermalObservation()
        return stop
    }

    /// What the run's thread does around the runtime. A stop asked for since
    /// the run began keeps it out of the runtime, which drops a stop from
    /// before its own run begins: the run ends with the stop's status. The
    /// latch ends when the runtime returns, however it ended, after any
    /// delivery under way.
    nonisolated static func runThread(_ stop: RunStop, _ run: () -> Int32) -> Int32 {
        guard stop.enter() else {
            stop.end()
            return 0
        }
        defer { stop.end() }
        return run()
    }

    /// A plain image boots read-only under its persistent per-image overlay
    /// disk in Documents, so guest state survives relaunch.
    private func prepareImageBoot(rootfs: URL) -> PreparedBoot? {
        if rootfs.pathExtension.lowercased() == "ext4" {
            do {
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o444],
                    ofItemAtPath: rootfs.path
                )
            } catch {
                print("Kernarium: cannot seal the ext4 rootfs read-only")
                return nil
            }
        }
        do {
            let overlay = try OverlayDisk.ensure(
                sizeGiB: configuration.overlaySizeGiB,
                rootfsFilename: rootfs.lastPathComponent,
                in: rootfs.deletingLastPathComponent()
            )
            return PreparedBoot(rootfs: rootfs, overlay: overlay)
        } catch {
            print(
                "Kernarium: cannot create " + "\(configuration.overlaySizeGiB) GiB overlay disk: \(error)"
            )
            return nil
        }
    }

    /// A bundle keeps its writable data disk beside its payload, so guest
    /// state survives the app being closed and reopened. The runtime creates
    /// and grows that disk.
    private func prepareBundleBoot(bundle: GuestBundle) -> PreparedBoot? {
        guard FileManager.default.isWritableFile(atPath: bundle.url.path) else {
            print("Kernarium: \(bundle.name) is not writable")
            return nil
        }
        return PreparedBoot(
            bundle: bundle,
            androidBootMode: configuration.androidBootMode,
            androidDataGiB: UInt32(configuration.androidDiskSizeGiB)
        )
    }

    fileprivate func guestRestarted(_ event: GuestRestartEvent) {
        guard phase == .running else { return }
        restartIndicator.apply(event)
        restarting = restartIndicator.restarting
        updateStylus()
        KernariumLog.shared.record("\(event)")
        if case .booted = event {
            // What the policy applied to the old kernel belongs to a kernel.
            GuestPersistence.shared.background?.guestDidRestart()
        }
    }

    func finished(result: Int32) {
        runStop = nil
        space?().runEnded()
        stopThermalObservation()
        restartIndicator.runEnded()
        restarting = false
        phase = .ended(result: result)
        if pendingSwitchFilename == nil && (result == 0 || result == -3) {
            // Clean shutdown: go straight to boot menu, no notice.
            phase = .idle
            stopRequested = false
            bootMenuVisible = true
        }
        if let pending = pendingSwitchFilename {
            pendingSwitchFilename = nil
            if result == 0 || result == -3 {
                // Clean power-off (-3 is the Linux halt status): the
                // process may start another run.
                phase = .idle
                stopRequested = false
                bootMenuVisible = false
                approveBoot(filename: pending)
                // A hibernate-swap counts only once the second guest's
                // run has actually started; its legs are the Tier 2
                // measurement the roadmap asks for.
                if phase == .running,
                    let swap = pendingHibernateSwap,
                    swap.toFilename == pending,
                    let record = swap.completed(at: Date())
                {
                    lastHibernateSwap = record
                    HibernateSwapStore.save(record)
                    KernariumLog.shared.record(record.summary)
                }
                pendingHibernateSwap = nil
            } else {
                pendingHibernateSwap = nil
                switchRefusal =
                    "The guest did not power off cleanly (result \(result)), so Kernarium "
                    + "cannot switch in this process. Relaunch to boot "
                    + "\(pending)."
            }
        } else {
            // The guest ended before a hibernate-swap asked it to power
            // off; there is no swap left to complete.
            pendingHibernateSwap = nil
        }
        updateStylus()
        UIApplication.shared.isIdleTimerDisabled = false
        KernariumLog.shared.record("runtime returned \(result)")
    }

    /// The Pencil reaches the guest while it runs, the application is active
    /// and the guest is awake, and it is neither between two boots, paused
    /// for space nor behind the serial console; going without lets go of what
    /// it held. A guest being resumed has its input ring off until the resume
    /// has run: a stroke begun meanwhile would be discarded with it.
    private func updateStylus() {
        stylus?.isActive =
            GuestStylusAdmission(
                runIsLive: phase == .running && !restarting, applicationIsActive: applicationActive,
                guestIsAwake: !session.isResumingGuest,
                heldElsewhere: stylusPausedForSpace || displayCovered
            ).isOpen
    }

    func applicationActiveChanged(_ active: Bool) {
        applicationActive = active
        updateStylus()
    }

    func spacePauseChanged(_ paused: Bool) {
        stylusPausedForSpace = paused
        updateStylus()
    }

    /// The serial console comes in front of the display, or goes away again.
    func displayCoveredChanged(_ covered: Bool) {
        displayCovered = covered
        updateStylus()
    }

    /// The application ends the run, as the screen closing does and Shut down
    /// over a paused guest. It states the intent at once and asks nothing of
    /// the runtime on the main actor: the guest is asked to write its storage
    /// back and is then stopped, on the queue of the runtime's other waiting
    /// calls, and the stop is made again until the run ends (`RunStop`). With
    /// no run in hand there is nothing to end.
    func stop() {
        stopRequested = true
        guard let stop = runStop else { return }
        if stop.request() { deliverStop(stop) }
    }

    /// What a start lacks in free space, nil when there is enough. A guest's
    /// disk grows as it writes: a start needs room for its first writes, and
    /// a bundle that has no data disk yet needs the first start's.
    static func startShortage(
        for selection: GuestSelection, freeBytes: UInt64
    ) -> StartSpace? {
        let firstStart: Bool
        if case let .bundle(bundle) = selection {
            firstStart = !FileManager.default.fileExists(
                atPath: bundle.dataDisk.path
            )
        } else {
            firstStart = false
        }
        return StartSpace(freeBytes: freeBytes, firstStart: firstStart)
    }

    /// What the screen calls the device: "iPad", "iPhone".
    static var deviceName: String { UIDevice.current.model }

    /// Check again, over a start the free space refused: the guest starts
    /// when there is room now.
    func retryStart() {
        guard let (view, geometry) = refusedStart else { return }
        start(view: view, geometry: geometry)
    }

    func dismissGPUBudgetWarning() {
        gpuBudgetWarning = nil
    }

    private func reportThermalState(phase: ThermalSamplePhase) {
        print(
            ThermalStateReport.line(
                phase: phase,
                state: ProcessInfo.processInfo.thermalState,
                uptime: ProcessInfo.processInfo.systemUptime
            )
        )
    }

    private func startThermalObservation() {
        reportThermalState(phase: .start)
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                EmulatorLauncher.shared.reportThermalState(phase: .change)
            }
        }
    }

    private func stopThermalObservation() {
        reportThermalState(phase: .finish)
        if let thermalObserver {
            NotificationCenter.default.removeObserver(thermalObserver)
            self.thermalObserver = nil
        }
    }
}
