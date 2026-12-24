// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import SwiftUI
import UIKit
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
    /// Logical (virtual) size: a sparse overlay reports its full disk
    /// size here even where nothing has been written.
    let sizeBytes: Int64
    /// Bytes actually allocated on the host volume; what deleting the
    /// entry would give back. Defaults to the logical size for entries
    /// constructed without a filesystem measurement.
    var allocatedSizeBytes: Int64? = nil
    let modified: Date?

    var onDiskBytes: Int64 { allocatedSizeBytes ?? sizeBytes }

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
        let onDisk = ByteCountFormatter.string(
            fromByteCount: onDiskBytes, countStyle: .file
        )
        // Sparse disks (overlays, converted raw images) allocate far
        // less than their virtual size; show both so the real usage
        // is not mistaken for the guest's disk capacity.
        let size =
            if sizeBytes > onDiskBytes + 1_048_576 {
                "\(onDisk) on disk of "
                    + ByteCountFormatter.string(
                        fromByteCount: sizeBytes, countStyle: .file)
            } else {
                "\(onDisk) on disk"
            }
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

/// Real host-volume usage of a guest file or bundle directory.
/// Allocated bytes come from `totalFileAllocatedSize` (falling back to
/// `fileAllocatedSize`), so sparse holes in overlay disks and
/// converted images count as the nothing they occupy, unlike the
/// logical file size. Directories (Android bundles) are summed
/// recursively. APFS clones share blocks, so a snapshot cloned from
/// an overlay can overstate the pair's combined usage until either
/// copy is written.
enum DiskUsage {
    struct Measurement: Equatable {
        var logicalBytes: Int64 = 0
        var allocatedBytes: Int64 = 0
    }

    static func measure(
        _ url: URL, fileManager: FileManager = .default
    ) -> Measurement {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isDirectoryKey, .fileSizeKey,
            .fileAllocatedSizeKey, .totalFileAllocatedSizeKey,
        ]
        var total = Measurement()
        func add(_ item: URL) {
            guard let values = try? item.resourceValues(forKeys: keys)
            else { return }
            if values.isDirectory == true { return }
            total.logicalBytes += Int64(values.fileSize ?? 0)
            total.allocatedBytes += Int64(
                values.totalFileAllocatedSize
                    ?? values.fileAllocatedSize
                    ?? values.fileSize
                    ?? 0
            )
        }
        let root = try? url.resourceValues(forKeys: keys)
        if root?.isDirectory == true {
            if let enumerator = fileManager.enumerator(
                at: url, includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles]
            ) {
                for case let item as URL in enumerator { add(item) }
            }
        } else {
            add(url)
        }
        return total
    }

    static func allocatedBytes(
        _ url: URL, fileManager: FileManager = .default
    ) -> Int64 {
        measure(url, fileManager: fileManager).allocatedBytes
    }
}

/// The boot menu shown on launch (unless the last guest boots automatically):
/// pick a guest to boot, manage the files in Documents, or import a new one.
struct BootMenuView: View {
    let boot: (String) -> Void
    /// The guest running now, when the menu is shown over it for a switch.
    /// Its row offers no Boot button, and other rows say Switch.
    var runningFilename: String?
    /// Hibernate-swap to a guest, when the menu is shown over a running
    /// one: quiesce first, switch only on confirmed settled storage.
    var hibernateBoot: ((String) -> Void)?

    @State private var entries: [BootMenuEntry] = []
    @State private var activeFilename = ""
    @State private var autoBootLast = false
    @State private var showingImporter = false
    @State private var importerPurpose: ImporterPurpose = .importFiles
    @State private var conversionProgress: Double?
    @State private var conversionStage = ""

    /// The one file importer serves both adding guests as-is and
    /// converting an image into a guest; two importer modifiers on one
    /// view do not both present.
    enum ImporterPurpose {
        case importFiles
        case convertImage
    }

    @State private var renameTarget: BootMenuEntry?
    @State private var renameText = ""
    @State private var deleteTarget: BootMenuEntry?
    @State private var errorMessage: String?
    @State private var settingsTarget: BootMenuEntry?
    @State private var snapshotsTarget: BootMenuEntry?
    @State private var containersPresented = false
    @State private var searchText = ""
    @State private var sortMode: SortMode = .name
    @State private var guestSettings: [String: GuestSettings] = [:]
    @State private var busy = false
    @State private var diagnosticsCopied = false
    @State private var logExportURL: URL?

    enum SortMode: String, CaseIterable, Identifiable {
        case name = "Name"
        case recentlyBooted = "Recently booted"
        case recentlyModified = "Recently modified"
        case size = "Size"
        var id: String { rawValue }
    }

    private var visibleGuests: [BootMenuEntry] {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        let guests = entries.filter(\.isBootable).filter {
            query.isEmpty
                || $0.name.localizedCaseInsensitiveContains(query)
        }
        return guests.sorted { first, second in
            let firstPinned = guestSettings[first.name]?.pinned ?? false
            let secondPinned = guestSettings[second.name]?.pinned ?? false
            if firstPinned != secondPinned { return firstPinned }
            switch sortMode {
            case .name:
                return first.name.localizedStandardCompare(second.name)
                    == .orderedAscending
            case .recentlyBooted:
                let firstDate = guestSettings[first.name]?.lastBootedAt
                    ?? .distantPast
                let secondDate = guestSettings[second.name]?.lastBootedAt
                    ?? .distantPast
                if firstDate != secondDate { return firstDate > secondDate }
                return first.name.localizedStandardCompare(second.name)
                    == .orderedAscending
            case .recentlyModified:
                let firstDate = first.modified ?? .distantPast
                let secondDate = second.modified ?? .distantPast
                if firstDate != secondDate { return firstDate > secondDate }
                return first.name.localizedStandardCompare(second.name)
                    == .orderedAscending
            case .size:
                if first.onDiskBytes != second.onDiskBytes {
                    return first.onDiskBytes > second.onDiskBytes
                }
                return first.name.localizedStandardCompare(second.name)
                    == .orderedAscending
            }
        }
    }

    private var storageSummary: String {
        let guests = entries.reduce(Int64(0)) { $0 + $1.onDiskBytes }
        let snapshots = GuestSnapshots.totalSizeBytes(documents: documents)
        var parts = [
            "Guests and overlays on disk "
                + ByteCountFormatter.string(
                    fromByteCount: guests, countStyle: .file),
            "snapshots "
                + ByteCountFormatter.string(
                    fromByteCount: snapshots, countStyle: .file),
        ]
        if let free = GuestSnapshots.availableBytes(documents: documents) {
            parts.append(
                ByteCountFormatter.string(
                    fromByteCount: free, countStyle: .file) + " free")
        }
        return parts.joined(separator: " · ")
    }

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
                Section {
                    Button {
                        importerPurpose = .convertImage
                        showingImporter = true
                    } label: {
                        Label(
                            "Convert image…",
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                    }
                    .disabled(conversionProgress != nil)
                    .accessibilityIdentifier("bootMenuConvertImageButton")
                    if let conversionProgress {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: conversionProgress)
                            Text(conversionStage)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("bootMenuConversionProgress")
                    }
                    Button {
                        importerPurpose = .importFiles
                        showingImporter = true
                    } label: {
                        Label(
                            "Import file…",
                            systemImage: "square.and.arrow.down"
                        )
                    }
                    .accessibilityIdentifier("bootMenuImportButton")
                } header: {
                    Text("Add a guest")
                } footer: {
                    Text(
                        "Convert turns an ISO, qcow2, raw or .xz disk "
                            + "image, a tar or Docker archive, or a folder "
                            + "holding a rootfs into a bootable guest."
                    )
                }
                Section {
                    if entries.filter(\.isBootable).isEmpty {
                        Text(Self.emptyGuestsMessage)
                            .foregroundStyle(.secondary)
                    } else if visibleGuests.isEmpty {
                        Text("No guests match the search.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(visibleGuests) { entry in
                        row(entry)
                    }
                } header: {
                    Text("Guests")
                } footer: {
                    Text(storageSummary)
                }
                if entries.contains(where: { !$0.isBootable }) {
                    Section("Overlay disks") {
                        ForEach(entries.filter { !$0.isBootable }) { entry in
                            row(entry)
                        }
                    }
                }
                JitBootMenuSection(guestRunning: runningFilename != nil)
                Section {
                    Button {
                        containersPresented = true
                    } label: {
                        Label(
                            "Containers inside the guest…",
                            systemImage: "shippingbox"
                        )
                    }
                    .accessibilityIdentifier("bootMenuContainersButton")
                    HibernateSwapRow(
                        runningFilename: runningFilename,
                        hibernateBoot: hibernateBoot
                    )
                } header: {
                    Text("Second system")
                } footer: {
                    Text(
                        "Run another rootfs inside the guest in "
                            + "namespaces, at native kernel speed, "
                            + "instead of booting a second kernel. "
                            + "Hibernate & switch settles the running "
                            + "guest before booting another."
                    )
                }
                Section("Docker image") {
                    DockerPullView { filename in
                        reload()
                        setActive(filename)
                    }
                }
                Section {
                    Button {
                        UIPasteboard.general.string =
                            KernariumDiagnostics.current(
                                activeFilename: activeFilename,
                                runningFilename: runningFilename,
                                storageSummary: storageSummary,
                                entries: entries
                            )
                        diagnosticsCopied = true
                    } label: {
                        Label(
                            diagnosticsCopied
                                ? "Diagnostics copied" : "Copy diagnostics",
                            systemImage: diagnosticsCopied
                                ? "checkmark" : "doc.on.clipboard"
                        )
                    }
                    .accessibilityIdentifier("bootMenuCopyDiagnosticsButton")
                    Button {
                        exportLog()
                    } label: {
                        Label(
                            "Export log…",
                            systemImage: "square.and.arrow.up"
                        )
                    }
                    .accessibilityIdentifier("bootMenuExportLogButton")
                } header: {
                    Text("Support")
                } footer: {
                    Text(
                        "Diagnostics copies the build, JIT readiness, "
                            + "storage and guest list. The log adds "
                            + "timestamped app events and the guest "
                            + "console output, so check it before "
                            + "sharing: it holds whatever the guest "
                            + "printed."
                    )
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
                }
            }
            .navigationTitle("Boot menu")
            .searchable(text: $searchText, prompt: "Search guests")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Picker("Sort by", selection: $sortMode) {
                            ForEach(SortMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                    }
                    .accessibilityLabel("Sort guests")
                }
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
            allowedContentTypes: importerPurpose == .convertImage
                ? Self.convertibleTypes : Self.importableTypes,
            allowsMultipleSelection: importerPurpose == .importFiles
        ) { result in
            switch result {
            case .success(let urls):
                if importerPurpose == .convertImage {
                    if let url = urls.first { convertImage(url) }
                } else {
                    importFiles(urls)
                }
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
        .sheet(isPresented: $containersPresented) {
            ContainersSheet()
        }
        .sheet(
            isPresented: Binding(
                get: { logExportURL != nil },
                set: { if !$0 { logExportURL = nil } }
            )
        ) {
            if let logExportURL {
                LogExportSheet(url: logExportURL) {
                    self.logExportURL = nil
                }
            }
        }
        .sheet(item: $snapshotsTarget) { entry in
            GuestSnapshotsSheet(
                entry: entry, isRunning: entry.name == runningFilename
            )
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
            if guestSettings[entry.name]?.pinned == true {
                Image(systemName: "pin.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Pinned")
            }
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
                    VStack(alignment: .trailing, spacing: 6) {
                        Button(runningFilename == nil ? "Boot" : "Switch") {
                            boot(entry.name)
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier(
                            "bootMenuBoot-\(entry.name)"
                        )
                        if runningFilename != nil, let hibernateBoot {
                            Button("Hibernate & switch") {
                                hibernateBoot(entry.name)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier(
                                "bootMenuHibernate-\(entry.name)"
                            )
                        }
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if entry.isBootable { setActive(entry.name) }
        }
        .swipeActions(edge: .leading) {
            if entry.isBootable {
                Button {
                    togglePinned(entry)
                } label: {
                    Label(
                        guestSettings[entry.name]?.pinned == true
                            ? "Unpin" : "Pin",
                        systemImage: "pin"
                    )
                }
                .tint(.orange)
            }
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
                if runningFilename != nil,
                    entry.name != runningFilename,
                    let hibernateBoot
                {
                    Button {
                        hibernateBoot(entry.name)
                    } label: {
                        Label(
                            "Hibernate & switch",
                            systemImage: "arrow.triangle.swap"
                        )
                    }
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
                Button {
                    togglePinned(entry)
                } label: {
                    Label(
                        guestSettings[entry.name]?.pinned == true
                            ? "Unpin" : "Pin",
                        systemImage: "pin"
                    )
                }
                if entry.kind != .bundle {
                    Button {
                        snapshotsTarget = entry
                    } label: {
                        Label(
                            "Snapshots…",
                            systemImage: "clock.arrow.circlepath"
                        )
                    }
                }
                Button {
                    duplicate(entry)
                } label: {
                    Label("Duplicate", systemImage: "plus.square.on.square")
                }
                .disabled(busy || entry.name == runningFilename)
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

    /// Everything the converter accepts; unknown extensions fall back to
    /// generic data so raw images with odd names can still be picked.
    private static var convertibleTypes: [UTType] {
        var types: [UTType] = [.data, .item, .diskImage, .folder]
        let extensions = [
            "iso", "qcow2", "qcow", "raw", "img", "ext4", "erofs",
            "squashfs", "tar", "xz", "gz",
        ]
        for ext in extensions {
            if let type = UTType(filenameExtension: ext) {
                types.append(type)
            }
        }
        return types
    }

    /// Converts the picked image into a guest in Documents, then makes
    /// it the active guest, as the settings converter does.
    private func convertImage(_ url: URL) {
        conversionProgress = 0
        conversionStage = "Reading image…"
        let documents = documents
        Task { @MainActor in
            defer {
                conversionProgress = nil
                conversionStage = ""
            }
            do {
                let filename = try await ImageConverter.convert(
                    source: url, documents: documents
                ) { fraction, stage in
                    Task { @MainActor in
                        conversionProgress = fraction
                        conversionStage = stage
                    }
                }
                reload()
                setActive(filename)
            } catch {
                errorMessage = "Conversion failed: "
                    + error.localizedDescription
            }
        }
    }

    /// Builds the shareable log file (diagnostics header plus the
    /// newest log tail) and presents it for sharing or saving.
    private func exportLog() {
        do {
            logExportURL = try KernariumLog.shared.makeExport(
                diagnostics: KernariumDiagnostics.current(
                    activeFilename: activeFilename,
                    runningFilename: runningFilename,
                    storageSummary: storageSummary,
                    entries: entries
                )
            )
        } catch {
            errorMessage = "Log export failed: "
                + error.localizedDescription
        }
    }

    private func reload() {
        let configuration = EmulatorConfiguration.load(defaults: defaults)
        activeFilename = configuration.rootfsFilename
        autoBootLast = configuration.autoBootLast
        entries = Self.entries(in: documents)
        guestSettings = GuestSettings.all(defaults: defaults)
    }

    private func togglePinned(_ entry: BootMenuEntry) {
        var settings = GuestSettings.load(
            filename: entry.name, defaults: defaults
        )
        settings.pinned.toggle()
        settings.save(filename: entry.name, defaults: defaults)
        reload()
    }

    /// Clones a guest with its overlay and settings under a fresh name.
    /// Refused for the running guest, whose overlay is open.
    private func duplicate(_ entry: BootMenuEntry) {
        guard entry.name != runningFilename, !busy else { return }
        let documents = documents
        let defaults = defaults
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    let manager = FileManager.default
                    let base = RootfsImage.guestBaseName(
                        forFilename: entry.name
                    )
                    let suffix = String(entry.name.dropFirst(base.count))
                    var candidate = base + "-copy" + suffix
                    var counter = 2
                    while manager.fileExists(
                        atPath: documents.appendingPathComponent(candidate).path
                    ) {
                        candidate = base + "-copy\(counter)" + suffix
                        counter += 1
                    }
                    try manager.copyItem(
                        at: documents.appendingPathComponent(entry.name),
                        to: documents.appendingPathComponent(candidate)
                    )
                    if entry.kind != .bundle {
                        let overlay = documents.appendingPathComponent(
                            OverlayDisk.filename(forRootfs: entry.name)
                        )
                        if manager.fileExists(atPath: overlay.path) {
                            try manager.copyItem(
                                at: overlay,
                                to: documents.appendingPathComponent(
                                    OverlayDisk.filename(
                                        forRootfs: candidate
                                    )
                                )
                            )
                        }
                    }
                    var settings = GuestSettings.load(
                        filename: entry.name, defaults: defaults
                    )
                    settings.autoBoot = false
                    settings.lastBootedAt = nil
                    settings.save(filename: candidate, defaults: defaults)
                }.value
                reload()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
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
            let usage = DiskUsage.measure(url, fileManager: fileManager)
            return BootMenuEntry(
                name: name,
                kind: kind,
                sizeBytes: usage.logicalBytes,
                allocatedSizeBytes: usage.allocatedBytes,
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
            GuestSnapshots.renameGuest(
                from: target.name, to: newName, documents: documents
            )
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

/// The exported log, ready to share or save, with its size and a
/// way to clear the stored log after a bug is captured.
private struct LogExportSheet: View {
    let url: URL
    let done: () -> Void

    @State private var cleared = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ShareLink(item: url) {
                        Label(
                            "Share log file…",
                            systemImage: "square.and.arrow.up"
                        )
                    }
                    .accessibilityIdentifier("logExportShareButton")
                    LabeledContent(
                        "Stored log",
                        value: ByteCountFormatter.string(
                            fromByteCount: KernariumLog.shared.sizeBytes,
                            countStyle: .file
                        )
                    )
                } footer: {
                    Text(
                        "The export holds the diagnostics summary and "
                            + "the newest log: app events and guest "
                            + "console output, including anything the "
                            + "guest printed or echoed."
                    )
                }
                Section {
                    Button(
                        cleared ? "Log cleared" : "Clear stored log",
                        role: .destructive
                    ) {
                        KernariumLog.shared.clear()
                        cleared = true
                    }
                    .disabled(cleared)
                    .accessibilityIdentifier("logExportClearButton")
                }
            }
            .navigationTitle("Export log")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { done() }
                }
            }
        }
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
