// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// One entry in Documents the boot menu can show: a bootable guest (rootfs
/// image or bundle) or a persistent overlay disk belonging to one.
struct BootMenuEntry: Identifiable, Equatable {
    enum Kind: Equatable {
        case image
        case tarRootfs
        case dockerArchive
        case bundle
        case overlay
    }

    let name: String
    let kind: Kind
    let sizeBytes: Int64
    let modified: Date?

    var id: String { name }
    var isBootable: Bool { kind != .overlay }

    var systemImage: String {
        switch kind {
        case .image: "internaldrive"
        case .tarRootfs: "archivebox"
        case .dockerArchive: "shippingbox.fill"
        case .bundle: "shippingbox"
        case .overlay: "externaldrive.badge.timemachine"
        }
    }

    var detail: String {
        let size = ByteCountFormatter.string(
            fromByteCount: sizeBytes, countStyle: .file
        )
        let kindName =
            switch kind {
            case .image: "Linux image"
            case .tarRootfs: "Tar rootfs"
            case .dockerArchive: "Docker archive"
            case .bundle: "Android guest"
            case .overlay: "Overlay disk"
            }
        guard let modified else { return "\(kindName) · \(size)" }
        let date = modified.formatted(date: .abbreviated, time: .shortened)
        return "\(kindName) · \(size) · \(date)"
    }
}

/// The boot menu shown on launch (unless the last guest boots automatically):
/// pick a guest to boot, manage the files in Documents, or import a new one.
struct BootMenuView: View {
    let boot: (String) -> Void
    /// The guest running now, when the menu is shown over it for a switch.
    /// Its row offers no Boot button, and other rows say Switch.
    var runningFilename: String?

    @State private var entries: [BootMenuEntry] = []
    @State private var activeFilename = ""
    @State private var autoBootLast = false
    @State private var showingImporter = false
    @State private var renameTarget: BootMenuEntry?
    @State private var renameText = ""
    @State private var deleteTarget: BootMenuEntry?
    @State private var errorMessage: String?
    @State private var settingsTarget: BootMenuEntry?

    private let documents = RootfsImage.documentsDirectory
    private let defaults = UserDefaults.standard

    private static var emptyGuestsMessage: String {
        let formats = [
            ".ext4, .erofs or .squashfs image",
            ".tar, .tar.gz or .tar.xz rootfs",
            ".docker.tar, .docker.tar.gz or .docker.tar.xz archive",
            ".\(GuestBundle.pathExtension) bundle",
        ]
        return "No guest images yet. Import a "
            + formats.joined(separator: ", a ") + "."
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Guests") {
                    if entries.filter(\.isBootable).isEmpty {
                        Text(Self.emptyGuestsMessage)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(entries.filter(\.isBootable)) { entry in
                        row(entry)
                    }
                }
                if entries.contains(where: { !$0.isBootable }) {
                    Section("Overlay disks") {
                        ForEach(entries.filter { !$0.isBootable }) { entry in
                            row(entry)
                        }
                    }
                }
                Section("Docker image") {
                    DockerPullView { filename in
                        reload()
                        setActive(filename)
                    }
                }
                Section {
                    Toggle("Boot last guest automatically", isOn: $autoBootLast)
                        .accessibilityIdentifier("bootMenuAutoBootToggle")
                        .onChange(of: autoBootLast) { _, value in
                            var configuration = EmulatorConfiguration.load(
                                defaults: defaults
                            )
                            configuration.autoBootLast = value
                            configuration.save(defaults: defaults)
                        }
                    Button {
                        showingImporter = true
                    } label: {
                        Label("Import file…", systemImage: "square.and.arrow.down")
                    }
                    .accessibilityIdentifier("bootMenuImportButton")
                }
            }
            .navigationTitle("Boot menu")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Refresh")
                }
            }
        }
        .onAppear { reload() }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: Self.importableTypes,
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                importFiles(urls)
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        .alert(
            "Rename",
            isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            )
        ) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) { renameTarget = nil }
            Button("Rename") { rename() }
        }
        .confirmationDialog(
            "Delete \(deleteTarget?.name ?? "")?",
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { delete() }
            Button("Cancel", role: .cancel) { deleteTarget = nil }
        } message: {
            Text("This removes the file from Documents. Guest state in it is lost.")
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .sheet(item: $settingsTarget) { entry in
            GuestSettingsSheet(entry: entry, defaults: defaults)
        }
    }

    @ViewBuilder
    private func row(_ entry: BootMenuEntry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.systemImage)
                .foregroundStyle(entry.isBootable ? .primary : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .lineLimit(1)
                Text(entry.detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if entry.name == activeFilename {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityLabel("Active guest")
            }
            if entry.isBootable {
                if entry.name == runningFilename {
                    Text("Running")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Button(runningFilename == nil ? "Boot" : "Switch") {
                        boot(entry.name)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("bootMenuBoot-\(entry.name)")
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if entry.isBootable { setActive(entry.name) }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                deleteTarget = entry
            } label: {
                Label("Delete", systemImage: "trash")
            }
            Button {
                renameTarget = entry
                renameText = entry.name
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            .tint(.orange)
        }
        .contextMenu {
            if entry.isBootable {
                Button {
                    boot(entry.name)
                } label: {
                    Label("Boot", systemImage: "play.fill")
                }
                Button {
                    setActive(entry.name)
                } label: {
                    Label("Set active", systemImage: "checkmark.circle")
                }
            }
            Button {
                renameTarget = entry
                renameText = entry.name
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            if entry.isBootable {
                Button {
                    settingsTarget = entry
                } label: {
                    Label("Guest settings", systemImage: "gearshape")
                }
            }
            Button(role: .destructive) {
                deleteTarget = entry
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    /// Everything the menu can list. The picker sees only the last
    /// extension, so `gz`/`xz` stand for the double-extension archive
    /// guests; generic data stays, as before, for oddly named images.
    private static var importableTypes: [UTType] {
        var types: [UTType] = [.data, .item, .diskImage, .folder]
        let extensions = [
            "ext4", "erofs", "squashfs", "tar", "gz", "xz",
            GuestBundle.pathExtension,
        ]
        for ext in extensions {
            if let type = UTType(filenameExtension: ext) {
                types.append(type)
            }
        }
        return types
    }

    private func reload() {
        let configuration = EmulatorConfiguration.load(defaults: defaults)
        activeFilename = configuration.rootfsFilename
        autoBootLast = configuration.autoBootLast
        entries = Self.entries(in: documents)
    }

    static func entries(
        in directory: URL,
        fileManager: FileManager = .default
    ) -> [BootMenuEntry] {
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .isDirectoryKey, .fileSizeKey,
            .contentModificationDateKey,
        ]
        guard
            let urls = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            )
        else { return [] }
        return urls.compactMap { url -> BootMenuEntry? in
            let name = url.lastPathComponent
            let values = try? url.resourceValues(forKeys: Set(keys))
            let kind: BootMenuEntry.Kind
            if OverlayDisk.isOverlayFilename(name) {
                kind = .overlay
            } else if GuestBundle.load(at: url, fileManager: fileManager) != nil {
                kind = .bundle
            } else if RootfsImage.validatedFilename(name) != nil,
                values?.isRegularFile == true
            {
                kind =
                    switch RootfsImage.archiveKind(forFilename: name) {
                    case .tarRootfs: .tarRootfs
                    case .dockerArchive: .dockerArchive
                    case nil: .image
                    }
            } else {
                return nil
            }
            return BootMenuEntry(
                name: name,
                kind: kind,
                sizeBytes: Int64(values?.fileSize ?? 0),
                modified: values?.contentModificationDate
            )
        }.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func setActive(_ filename: String) {
        var configuration = EmulatorConfiguration.load(defaults: defaults)
        configuration.rootfsFilename = filename
        configuration.save(defaults: defaults)
        activeFilename = filename
    }

    private func rename() {
        guard let target = renameTarget else { return }
        renameTarget = nil
        let newName = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, newName != target.name,
            (newName as NSString).lastPathComponent == newName
        else { return }
        // The runtime names the image in a UBD kernel argument, which
        // cannot carry spaces, colons, commas or quotes; such a name
        // would silently stop being bootable.
        guard RootfsImage.namesOnKernelCommandLine(newName) else {
            errorMessage = "Names cannot contain spaces, colons, commas or quotes."
            return
        }
        do {
            try FileManager.default.moveItem(
                at: documents.appendingPathComponent(target.name),
                to: documents.appendingPathComponent(newName)
            )
            // Keep the overlay with its image. Archive guests have one too:
            // it holds the unpacked rootfs and all later guest state.
            if [.image, .tarRootfs, .dockerArchive].contains(target.kind) {
                let oldOverlay = documents.appendingPathComponent(
                    OverlayDisk.filename(forRootfs: target.name)
                )
                let newOverlay = documents.appendingPathComponent(
                    OverlayDisk.filename(forRootfs: newName)
                )
                if FileManager.default.fileExists(atPath: oldOverlay.path),
                    !FileManager.default.fileExists(atPath: newOverlay.path)
                {
                    try? FileManager.default.moveItem(
                        at: oldOverlay, to: newOverlay
                    )
                }
            }
            if activeFilename == target.name { setActive(newName) }
            GuestSettings.rename(from: target.name, to: newName, defaults: defaults)
            reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func delete() {
        guard let target = deleteTarget else { return }
        deleteTarget = nil
        do {
            try FileManager.default.removeItem(
                at: documents.appendingPathComponent(target.name)
            )
            GuestSettings.remove(filename: target.name, defaults: defaults)
            reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func importFiles(_ urls: [URL]) {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            var isDirectory: ObjCBool = false
            let isFolder =
                FileManager.default.fileExists(
                    atPath: url.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
            // A folder holding a rootfs converts to a .tar guest; a
            // .kern bundle is a directory too, but copies as itself.
            if isFolder,
                url.pathExtension.lowercased() != GuestBundle.pathExtension
            {
                let documents = documents
                Task { @MainActor in
                    defer {
                        if scoped {
                            url.stopAccessingSecurityScopedResource()
                        }
                    }
                    do {
                        _ = try await ImageConverter.convert(
                            source: url, documents: documents
                        ) { _, _ in }
                        reload()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                continue
            }
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            let destination = documents.appendingPathComponent(
                url.lastPathComponent
            )
            do {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.copyItem(at: url, to: destination)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        reload()
    }
}

/// Per-guest memory, disk size and auto-boot, edited from the boot menu.
/// Values start from the guest's stored settings or the global ones, and
/// saving stores them for this guest alone.
private struct GuestSettingsSheet: View {
    let entry: BootMenuEntry
    let defaults: UserDefaults

    @Environment(\.dismiss) private var dismiss
    @State private var memoryMiB: Int
    @State private var diskGiB: Int
    @State private var autoBoot: Bool

    private let maximumMemoryMiB: Int

    init(entry: BootMenuEntry, defaults: UserDefaults) {
        self.entry = entry
        self.defaults = defaults
        let global = EmulatorConfiguration.load(defaults: defaults)
        let stored = GuestSettings.load(filename: entry.name, defaults: defaults)
        maximumMemoryMiB = max(
            EmulatorConfiguration.guestMemoryRangeMiB.lowerBound,
            global.maximumGuestMemoryMiB(vCPUCount: global.vCPUCount)
        )
        _memoryMiB = State(
            initialValue: min(
                stored.guestMemoryMiB ?? global.guestMemoryMiB, maximumMemoryMiB
            )
        )
        _diskGiB = State(
            initialValue: entry.kind == .bundle
                ? stored.androidDiskSizeGiB ?? global.androidDiskSizeGiB
                : stored.overlaySizeGiB ?? global.overlaySizeGiB
        )
        _autoBoot = State(initialValue: stored.autoBoot)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(entry.name) {
                    Stepper(
                        "Guest RAM: \(memoryMiB) MiB",
                        value: $memoryMiB,
                        in: EmulatorConfiguration.guestMemoryRangeMiB
                            .lowerBound...maximumMemoryMiB,
                        step: EmulatorConfiguration.guestMemoryStepMiB
                    )
                    diskStepper
                    Toggle("Boot automatically at launch", isOn: $autoBoot)
                    Text(
                        "Applies to this guest alone, from its next boot. "
                            + "Disk sizes only ever grow."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Guest settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                }
            }
        }
    }

    @ViewBuilder
    private var diskStepper: some View {
        if entry.kind == .bundle {
            Stepper(
                "Android data disk: \(diskGiB) GiB",
                value: $diskGiB,
                in: EmulatorConfiguration.androidDiskSizeRangeGiB
            )
        } else {
            Stepper(
                "Overlay disk: \(diskGiB) GiB",
                value: $diskGiB,
                in: EmulatorConfiguration.overlaySizeRangeGiB
            )
        }
    }

    private func save() {
        var settings = GuestSettings.load(filename: entry.name, defaults: defaults)
        settings.guestMemoryMiB = memoryMiB
        if entry.kind == .bundle {
            settings.androidDiskSizeGiB = diskGiB
        } else {
            settings.overlaySizeGiB = diskGiB
        }
        settings.save(filename: entry.name, defaults: defaults)
        if autoBoot {
            GuestSettings.setAutoBoot(filename: entry.name, defaults: defaults)
        } else if settings.autoBoot {
            GuestSettings.setAutoBoot(filename: nil, defaults: defaults)
        }
        dismiss()
    }
}
