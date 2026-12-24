// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import SwiftUI

/// A point-in-time copy of one guest's overlay disk: all guest state for
/// archive guests, and every change over the base image for plain ones.
/// Snapshots live in Documents/Snapshots, outside the boot menu scan, with
/// a JSON index beside them. Copies are APFS clones where the filesystem
/// allows, so a snapshot of a mostly-empty overlay costs little until the
/// guest writes.
struct GuestSnapshot: Identifiable, Codable, Equatable {
    let id: UUID
    let guestFilename: String
    var label: String
    let createdAt: Date
    /// File name inside the Snapshots directory.
    let overlayFilename: String
    let sizeBytes: Int64

    var detail: String {
        let size = ByteCountFormatter.string(
            fromByteCount: sizeBytes, countStyle: .file
        )
        let date = createdAt.formatted(date: .abbreviated, time: .shortened)
        return "\(size) · \(date)"
    }
}

enum GuestSnapshotError: LocalizedError {
    case noOverlay(String)
    case notEnoughSpace(needed: Int64, available: Int64)
    case missingFile(String)

    var errorDescription: String? {
        switch self {
        case .noOverlay(let guest):
            "\(guest) has no overlay disk yet. Boot it once, shut it down, "
                + "then take a snapshot."
        case .notEnoughSpace(let needed, let available):
            "Not enough free space: the snapshot needs "
                + ByteCountFormatter.string(
                    fromByteCount: needed, countStyle: .file
                )
                + " and "
                + ByteCountFormatter.string(
                    fromByteCount: available, countStyle: .file
                )
                + " is available."
        case .missingFile(let name):
            "Snapshot file \(name) is missing."
        }
    }
}

enum GuestSnapshots {
    static func directory(
        documents: URL = RootfsImage.documentsDirectory
    ) -> URL {
        documents.appendingPathComponent("Snapshots", isDirectory: true)
    }

    private static func indexURL(documents: URL) -> URL {
        directory(documents: documents).appendingPathComponent("index.json")
    }

    static func all(
        documents: URL = RootfsImage.documentsDirectory
    ) -> [GuestSnapshot] {
        guard let data = try? Data(contentsOf: indexURL(documents: documents)),
            let decoded = try? JSONDecoder().decode(
                [GuestSnapshot].self, from: data
            )
        else { return [] }
        return decoded.sorted { $0.createdAt > $1.createdAt }
    }

    static func forGuest(
        _ guestFilename: String,
        documents: URL = RootfsImage.documentsDirectory
    ) -> [GuestSnapshot] {
        all(documents: documents).filter { $0.guestFilename == guestFilename }
    }

    /// Real on-disk usage of the snapshot files, measured now rather
    /// than trusting the index: sparse overlays allocate far less
    /// than their virtual size, and older indexes recorded that
    /// virtual size.
    static func totalSizeBytes(
        documents: URL = RootfsImage.documentsDirectory
    ) -> Int64 {
        all(documents: documents).reduce(0) { total, snapshot in
            let url = fileURL(snapshot, documents: documents)
            guard FileManager.default.fileExists(atPath: url.path)
            else { return total }
            return total + DiskUsage.allocatedBytes(url)
        }
    }

    static func fileURL(
        _ snapshot: GuestSnapshot,
        documents: URL = RootfsImage.documentsDirectory
    ) -> URL {
        directory(documents: documents)
            .appendingPathComponent(snapshot.overlayFilename)
    }

    /// Copies the guest's current overlay into a new snapshot. The guest
    /// must not be running: its overlay is open and changing.
    static func create(
        guestFilename: String,
        label: String,
        documents: URL = RootfsImage.documentsDirectory
    ) throws -> GuestSnapshot {
        let manager = FileManager.default
        let overlay = documents.appendingPathComponent(
            OverlayDisk.filename(forRootfs: guestFilename)
        )
        guard manager.fileExists(atPath: overlay.path) else {
            throw GuestSnapshotError.noOverlay(guestFilename)
        }
        let size = DiskUsage.allocatedBytes(overlay)
        if let available = availableBytes(documents: documents),
            available < size
        {
            throw GuestSnapshotError.notEnoughSpace(
                needed: size, available: available
            )
        }
        let snapshotsDirectory = directory(documents: documents)
        try manager.createDirectory(
            at: snapshotsDirectory, withIntermediateDirectories: true
        )
        let id = UUID()
        let overlayFilename = "\(id.uuidString).overlay.ext4"
        try manager.copyItem(
            at: overlay,
            to: snapshotsDirectory.appendingPathComponent(overlayFilename)
        )
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let snapshot = GuestSnapshot(
            id: id,
            guestFilename: guestFilename,
            label: trimmed.isEmpty ? "Snapshot" : trimmed,
            createdAt: Date(),
            overlayFilename: overlayFilename,
            sizeBytes: size
        )
        try store(all(documents: documents) + [snapshot], documents: documents)
        return snapshot
    }

    /// Replaces the guest's overlay with the snapshot's. The overlay being
    /// replaced is first kept as its own snapshot, so a restore can itself
    /// be undone. The guest must not be running.
    static func restore(
        _ snapshot: GuestSnapshot,
        documents: URL = RootfsImage.documentsDirectory
    ) throws {
        let manager = FileManager.default
        let source = fileURL(snapshot, documents: documents)
        guard manager.fileExists(atPath: source.path) else {
            throw GuestSnapshotError.missingFile(snapshot.overlayFilename)
        }
        let overlay = documents.appendingPathComponent(
            OverlayDisk.filename(forRootfs: snapshot.guestFilename)
        )
        if manager.fileExists(atPath: overlay.path) {
            _ = try create(
                guestFilename: snapshot.guestFilename,
                label: "Before restoring \(snapshot.label)",
                documents: documents
            )
            try manager.removeItem(at: overlay)
        }
        try manager.copyItem(at: source, to: overlay)
    }

    static func delete(
        _ snapshot: GuestSnapshot,
        documents: URL = RootfsImage.documentsDirectory
    ) throws {
        let manager = FileManager.default
        let file = fileURL(snapshot, documents: documents)
        if manager.fileExists(atPath: file.path) {
            try manager.removeItem(at: file)
        }
        try store(
            all(documents: documents).filter { $0.id != snapshot.id },
            documents: documents
        )
    }

    /// Carries snapshots with a renamed guest, like its overlay and
    /// settings already move.
    static func renameGuest(
        from oldName: String,
        to newName: String,
        documents: URL = RootfsImage.documentsDirectory
    ) {
        let snapshots = all(documents: documents)
        guard snapshots.contains(where: { $0.guestFilename == oldName })
        else { return }
        let renamed = snapshots.map { snapshot -> GuestSnapshot in
            guard snapshot.guestFilename == oldName else { return snapshot }
            return GuestSnapshot(
                id: snapshot.id,
                guestFilename: newName,
                label: snapshot.label,
                createdAt: snapshot.createdAt,
                overlayFilename: snapshot.overlayFilename,
                sizeBytes: snapshot.sizeBytes
            )
        }
        try? store(renamed, documents: documents)
    }

    static func availableBytes(
        documents: URL = RootfsImage.documentsDirectory
    ) -> Int64? {
        let values = try? documents.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey
        ])
        return values?.volumeAvailableCapacityForImportantUsage
    }


    private static func store(
        _ snapshots: [GuestSnapshot], documents: URL
    ) throws {
        try FileManager.default.createDirectory(
            at: directory(documents: documents),
            withIntermediateDirectories: true
        )
        let data = try JSONEncoder().encode(snapshots)
        try data.write(to: indexURL(documents: documents), options: .atomic)
    }
}

/// Snapshot list for one guest: take, restore, export and delete. Restore
/// and create are refused while the guest runs, since its overlay is open.
struct GuestSnapshotsSheet: View {
    let entry: BootMenuEntry
    let isRunning: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var snapshots: [GuestSnapshot] = []
    @State private var newLabel = ""
    @State private var restoreTarget: GuestSnapshot?
    @State private var deleteTarget: GuestSnapshot?
    @State private var busy = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section("New snapshot") {
                    TextField("Label (optional)", text: $newLabel)
                    Button {
                        create()
                    } label: {
                        Label(
                            "Snapshot current state",
                            systemImage: "camera.on.rectangle"
                        )
                    }
                    .disabled(busy || isRunning)
                    if isRunning {
                        Text(
                            "Shut the guest down first: its disk is in use "
                                + "while it runs."
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                }
                Section("Snapshots") {
                    if snapshots.isEmpty {
                        Text("No snapshots yet.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(snapshots) { snapshot in
                        HStack(spacing: 12) {
                            Image(systemName: "clock.arrow.circlepath")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(snapshot.label).lineLimit(1)
                                Text(snapshot.detail)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Restore") { restoreTarget = snapshot }
                                .buttonStyle(.bordered)
                                .disabled(busy || isRunning)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                deleteTarget = snapshot
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                        .contextMenu {
                            ShareLink(
                                item: GuestSnapshots.fileURL(snapshot)
                            ) {
                                Label("Export…", systemImage: "square.and.arrow.up")
                            }
                            Button(role: .destructive) {
                                deleteTarget = snapshot
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
                if busy {
                    Section {
                        HStack {
                            ProgressView()
                            Text("Working…").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle(entry.name)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear { reload() }
        .confirmationDialog(
            "Restore \(restoreTarget?.label ?? "")?",
            isPresented: Binding(
                get: { restoreTarget != nil },
                set: { if !$0 { restoreTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Restore") { restore() }
            Button("Cancel", role: .cancel) { restoreTarget = nil }
        } message: {
            Text(
                "The guest returns to this state. Its current state is "
                    + "kept as a new snapshot first."
            )
        }
        .confirmationDialog(
            "Delete \(deleteTarget?.label ?? "")?",
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { delete() }
            Button("Cancel", role: .cancel) { deleteTarget = nil }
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
    }

    private func reload() {
        snapshots = GuestSnapshots.forGuest(entry.name)
    }

    private func create() {
        let guest = entry.name
        let label = newLabel
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try GuestSnapshots.create(
                        guestFilename: guest, label: label
                    )
                }.value
                newLabel = ""
                reload()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func restore() {
        guard let target = restoreTarget else { return }
        restoreTarget = nil
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try GuestSnapshots.restore(target)
                }.value
                reload()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func delete() {
        guard let target = deleteTarget else { return }
        deleteTarget = nil
        do {
            try GuestSnapshots.delete(target)
            reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
