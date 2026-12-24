// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct EmulatorSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var microphone = MicrophoneSetting.shared
    @AppStorage("console.gestureSensitivity") private var gestureSensitivity = 500.0
    @AppStorage("console.terminalType") private var terminalType = "xterm-256color"

    @State private var configuration: EmulatorConfiguration
    @State private var backgroundMode: BackgroundMode
    @State private var rootfsFilenames: [String]
    @State private var showingImageImporter = false
    @State private var conversionProgress: Double?
    @State private var conversionStage = ""
    @State private var conversionError: String?

    private let maximumVCPUCount: Int
    private let defaults: UserDefaults
    private let documentsDirectory: URL

    /// The most guest RAM the memory limit leaves at the chosen vCPU count.
    private var maximumGuestMemoryMiB: Int {
        configuration.maximumGuestMemoryMiB(
            vCPUCount: configuration.vCPUCount
        )
    }

    private var androidBundleSelected: Bool {
        RootfsImage.selection(
            named: configuration.rootfsFilename,
            in: documentsDirectory
        )?.flavor == .android
    }

    init(
        defaults: UserDefaults = .standard,
        physicalProcessorCount: Int = EmulatorConfiguration.physicalProcessorCount,
        documentsDirectory: URL = RootfsImage.documentsDirectory
    ) {
        let loaded = EmulatorConfiguration.load(
            defaults: defaults,
            physicalProcessorCount: physicalProcessorCount,
            documentsDirectory: documentsDirectory
        )
        self.maximumVCPUCount = EmulatorConfiguration.maximumVCPUCount(
            physicalProcessorCount: physicalProcessorCount
        )
        self.defaults = defaults
        self.documentsDirectory = documentsDirectory
        let availableRootfsFilenames = RootfsImage.availableFilenames(
            in: documentsDirectory
        )
        _rootfsFilenames = State(
            initialValue: availableRootfsFilenames.contains(
                loaded.rootfsFilename
            ) ? availableRootfsFilenames : [loaded.rootfsFilename] + availableRootfsFilenames)
        _configuration = State(initialValue: loaded)
        let background = BackgroundSettings(defaults: defaults)
        _backgroundMode = State(
            initialValue: background.mode(forGuest: loaded.rootfsFilename)
        )
    }

    /// The window is offered only where iOS can show it; a guest that already
    /// chose it keeps showing as chosen.
    private var offeredBackgroundModes: [BackgroundMode] {
        BackgroundMode.allCases.filter {
            $0 != .pictureInPicture || $0 == backgroundMode || GuestPictureInPicture.isSupported
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Hardware") {
                    Button {
                        configuration.applyGamingPreset(
                            maximumVCPUCount: maximumVCPUCount
                        )
                    } label: {
                        Label(
                            "Gaming preset (Steam/GPU)",
                            systemImage: "gamecontroller"
                        )
                    }
                    .accessibilityIdentifier("gamingPresetButton")

                    Text(
                        "Point resolution, auto-resize, 4 vCPUs and "
                            + "default RAM, leaving the GPU budget headroom."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                    Toggle("Retina mode", isOn: $configuration.retinaMode)
                        .accessibilityIdentifier("retinaModeToggle")

                    Toggle(
                        "Automatically resize guest display",
                        isOn: $configuration.autoResizeGuest
                    )
                    .accessibilityIdentifier("autoResizeGuestToggle")

                    Text(
                        "When off, the guest keeps its resolution and is "
                            + "fitted to the view. A resolution set in the "
                            + "guest pauses automatic resizing until the " + "guest restarts."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                    Stepper(
                        "vCPUs: \(configuration.vCPUCount)",
                        value: $configuration.vCPUCount,
                        in: 1...maximumVCPUCount
                    )
                    .accessibilityIdentifier("vCPUCountStepper")
                    .onChange(of: configuration.vCPUCount) { oldCount, _ in
                        configuration.vCPUCountChanged(from: oldCount)
                    }

                    // Where no size fits (the bound is zero) the stepper has no
                    // size to offer, so it is left out.
                    if maximumGuestMemoryMiB > 0 {
                        Stepper(
                            "Guest RAM: \(configuration.guestMemoryMiB) MiB",
                            value: $configuration.guestMemoryMiB,
                            in: EmulatorConfiguration.guestMemoryRangeMiB
                                .lowerBound...maximumGuestMemoryMiB,
                            step: EmulatorConfiguration.guestMemoryStepMiB
                        )
                        .accessibilityIdentifier("guestMemoryStepper")
                    }

                    if maximumGuestMemoryMiB > 0, maximumGuestMemoryMiB < EmulatorConfiguration.guestMemoryCeilingMiB {
                        Text(
                            "With \(configuration.vCPUCount) \(configuration.vCPUCount == 1 ? "vCPU" : "vCPUs"), "
                                + "guest RAM can be at most " + "\(maximumGuestMemoryMiB) MiB. More "
                                + "vCPUs lower it."
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("guestMemoryLimitNote")
                    }

                    Toggle(
                        "Boot last guest automatically",
                        isOn: $configuration.autoBootLast
                    )
                    .accessibilityIdentifier("autoBootLastToggle")

                    Stepper(
                        "Overlay FS: \(configuration.overlaySizeGiB) GiB",
                        value: $configuration.overlaySizeGiB,
                        in: EmulatorConfiguration.overlaySizeRangeGiB
                    )
                    .accessibilityIdentifier("overlaySizeStepper")

                    Stepper(
                        "Console font: \(configuration.consoleFontSize) pt",
                        value: $configuration.consoleFontSize,
                        in: EmulatorConfiguration.consoleFontSizeRange
                    )
                    .accessibilityIdentifier("consoleFontSizeStepper")

                    Text("Console font size applies at next launch.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    Picker("Terminal type", selection: $terminalType) {
                        Text("xterm-256color").tag("xterm-256color")
                        Text("xterm").tag("xterm")
                        Text("screen-256color").tag("screen-256color")
                        Text("linux").tag("linux")
                        Text("vt100").tag("vt100")
                    }
                    .accessibilityIdentifier("terminalTypePicker")

                    VStack(alignment: .leading) {
                        Text(
                            "Gesture sensitivity: \(Int(gestureSensitivity)) pt/s"
                        )
                        Slider(
                            value: $gestureSensitivity,
                            in: 200...1000,
                            step: 50
                        )
                        .accessibilityIdentifier("gestureSensitivitySlider")
                        Text(
                            "Lower is more sensitive: a slower flick "
                                + "moves the cursor. Higher favours scrolling."
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                }

                // Unlike the rest of the form this applies at once, whatever
                // Save or Cancel does: turning it on is when iOS asks for
                // access (see MicrophoneSetting).
                Section("Microphone") {
                    Toggle(
                        "Microphone",
                        isOn: Binding(
                            get: { microphone.isOn },
                            set: { microphone.setOn($0) }
                        )
                    )
                    .accessibilityIdentifier("microphoneToggle")

                    Text(
                        MicrophoneSetting.explanation(
                            isOn: microphone.isOn,
                            access: microphone.access
                        )
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                    if microphone.isOn, microphone.access == .denied {
                        Button("Open Settings") {
                            if let url = URL(
                                string: UIApplication.openSettingsURLString
                            ) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .accessibilityIdentifier("microphoneOpenSettingsButton")
                    }
                }

                Section("Storage") {
                    Picker(
                        "Root filesystem",
                        selection: $configuration.rootfsFilename
                    ) {
                        ForEach(rootfsFilenames, id: \.self) { filename in
                            Text(filename).tag(filename)
                        }
                    }
                    .accessibilityIdentifier("rootfsPicker")

                    if androidBundleSelected {
                        Stepper(
                            "Android disk: \(configuration.androidDiskSizeGiB) GiB",
                            value: $configuration.androidDiskSizeGiB,
                            in: EmulatorConfiguration.androidDiskSizeRangeGiB
                        )
                        .accessibilityIdentifier("androidDiskSizeStepper")

                        Picker(
                            "Android boot",
                            selection: $configuration.androidBootMode
                        ) {
                            ForEach(AndroidBootMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .accessibilityIdentifier("androidBootModePicker")
                    }

                    Button {
                        showingImageImporter = true
                    } label: {
                        Label("Convert image…", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(conversionProgress != nil)
                    .accessibilityIdentifier("convertImageButton")

                    if let conversionProgress {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: conversionProgress)
                            Text(conversionStage)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("conversionProgress")
                    }

                    DockerPullView(documents: documentsDirectory) { filename in
                        var available = RootfsImage.availableFilenames(
                            in: documentsDirectory
                        )
                        if !available.contains(filename) {
                            available.append(filename)
                            available.sort {
                                $0.localizedStandardCompare($1) == .orderedAscending
                            }
                        }
                        rootfsFilenames = available
                        configuration.rootfsFilename = filename
                    }

                    Text(
                        "EROFS, ext4 and squashfs images, .tar, .tar.gz and "
                            + ".tar.xz rootfs archives, .docker.tar, "
                            + ".docker.tar.gz and .docker.tar.xz archives, and "
                            + ".\(GuestBundle.pathExtension) guest bundles are "
                            + "loaded from Documents. Tar and Docker guests "
                            + "unpack into their overlay disk on first boot "
                            + "and sign in as root on the serial console, so "
                            + "give the overlay room for the unpacked system. "
                            + "Convert turns an ISO, qcow2, raw or .xz disk "
                            + "image, or a tar or Docker archive, into a guest."
                    )
                }

                Section("Background") {
                    Picker(
                        "When Kernarium is in the background",
                        selection: $backgroundMode
                    ) {
                        ForEach(offeredBackgroundModes) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .accessibilityIdentifier("backgroundModePicker")

                    Text(backgroundMode.explanation)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .onChange(of: configuration.rootfsFilename) { _, filename in
                    let background = BackgroundSettings(defaults: defaults)
                    backgroundMode = background.mode(forGuest: filename)
                }

                Section {
                    Text("Changes take effect the next time the app launches.")
                }
            }
            .fileImporter(
                isPresented: $showingImageImporter,
                allowedContentTypes: Self.convertibleTypes,
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        convert(url)
                    }
                case .failure(let error):
                    conversionError = error.localizedDescription
                }
            }
            .alert(
                "Conversion failed",
                isPresented: Binding(
                    get: { conversionError != nil },
                    set: { if !$0 { conversionError = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(conversionError ?? "")
            }
            .navigationTitle("Emulator settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        save()
                    }
                    .accessibilityIdentifier("settingsSaveButton")
                }
            }
        }
    }

    /// Everything the converter accepts; unknown extensions fall back to
    /// generic data so raw images with odd names can still be picked.
    private static var convertibleTypes: [UTType] {
        var types: [UTType] = [.data, .item, .diskImage, .folder]
        for ext in ["iso", "qcow2", "qcow", "raw", "img", "ext4", "erofs", "squashfs", "tar", "xz", "gz"] {
            if let type = UTType(filenameExtension: ext) {
                types.append(type)
            }
        }
        return types
    }

    private func convert(_ url: URL) {
        conversionProgress = 0
        conversionStage = "Reading image…"
        let documents = documentsDirectory
        Task {
            do {
                let filename = try await ImageConverter.convert(
                    source: url, documents: documents
                ) { fraction, stage in
                    Task { @MainActor in
                        conversionProgress = fraction
                        conversionStage = stage
                    }
                }
                var available = RootfsImage.availableFilenames(in: documents)
                if !available.contains(filename) {
                    available.append(filename)
                    available.sort {
                        $0.localizedStandardCompare($1) == .orderedAscending
                    }
                }
                rootfsFilenames = available
                configuration.rootfsFilename = filename
            } catch {
                conversionError = error.localizedDescription
            }
            conversionProgress = nil
            conversionStage = ""
        }
    }

    private func save() {
        configuration.save(defaults: defaults)
        let background = BackgroundSettings(defaults: defaults)
        background.setMode(
            backgroundMode,
            forGuest: configuration.rootfsFilename
        )
        dismiss()
    }
}
