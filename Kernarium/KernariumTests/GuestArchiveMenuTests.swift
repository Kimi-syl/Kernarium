// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import Kernarium

/// Boot-menu recognition of tar and Docker archive guests: the full
/// double suffix decides, overlay naming strips it whole, and the menu
/// labels the two kinds. Destination:
/// KernariumTests/GuestArchiveMenuTests.swift. These test piece C's own
/// API (RootfsImage.archiveKind / guestBaseName, BootMenuEntry.Kind),
/// not the TarRootfs API in TarRootfsTests.swift.
///
/// Reconciled against menu.patch: every call below that the patch
/// introduces matches it exactly — `RootfsImage.archiveKind(forFilename:)`
/// returning `ArchiveKind?` (`.tarRootfs` / `.dockerArchive`),
/// `RootfsImage.guestBaseName(forFilename:)`, `BootMenuEntry.Kind`
/// `.tarRootfs` / `.dockerArchive` with `archivebox` /
/// `shippingbox.fill` system images and "Tar rootfs" / "Docker
/// archive" kind names, and `OverlayDisk.filename(forRootfs:)` built
/// on `guestBaseName`.
///
/// One gap the patch does not close: it contains no `isBootable` hunk.
/// If the pre-existing definition enumerates kinds (e.g. `.image` /
/// `.bundle` only), archive guests will not be bootable and
/// `bootMenuLabelsArchiveGuests` will fail until the patch adds
/// `.tarRootfs` / `.dockerArchive` there. The expectation is kept
/// deliberately — weakening it would hide the gap.
///
/// The remaining calls (`validatedFilename`, `availableFilenames`,
/// `selection(named:in:)`, `BootMenuView.entries(in:)`,
/// `BootMenuEntry(name:kind:sizeBytes:modified:)`, `detail`,
/// `makeScratchDirectory`) are pre-existing repo API that menu.patch
/// only touches in context lines, so they cannot be verified from the
/// patch alone; they are unchanged from the original draft, which was
/// matched against repo usage.
struct GuestArchiveMenuTests {
    @Test
    func archiveKindReadsTheFullDoubleSuffix() {
        let tar = [
            "alpine.tar", "alpine.tar.gz", "fedora.tar.xz",
            "fedora-45.minimal.tar.xz", "FEDORA.TAR.XZ",
        ]
        for name in tar {
            #expect(RootfsImage.archiveKind(forFilename: name) == .tarRootfs, "\(name)")
            #expect(RootfsImage.validatedFilename(name) == name, "\(name)")
        }
        let docker = [
            "app.docker.tar", "app.docker.tar.gz", "app.docker.tar.xz",
            "my.app.docker.tar.gz",
        ]
        for name in docker {
            #expect(
                RootfsImage.archiveKind(forFilename: name) == .dockerArchive,
                "\(name)"
            )
            #expect(RootfsImage.validatedFilename(name) == name, "\(name)")
        }
        // The last extension alone never makes a guest: a bare .gz/.xz is
        // converter input at most, and other compressors are not offered.
        for name in [
            "rootfs.gz", "rootfs.xz", "app.docker.gz", "rootfs.tar.bz2",
            "rootfs.tgz", "rootfs.tar.gz.bak", ".tar.gz", ".docker.tar",
            // A stem of "." alone is not a guest either.
            "..tar.gz", "..docker.tar",
        ] {
            #expect(RootfsImage.archiveKind(forFilename: name) == nil, "\(name)")
            #expect(RootfsImage.validatedFilename(name) == nil, "\(name)")
        }
        // Suffix recognition is not validation: names the kernel command
        // line cannot carry, and paths, still fail validatedFilename.
        for name in ["my disk.tar.gz", "a,b.tar.xz", "../fedora.tar.xz"] {
            #expect(RootfsImage.validatedFilename(name) == nil, "\(name)")
        }
        // Plain images keep validating exactly as before.
        for name in ["kde.erofs", "alpine.ext4", "live.squashfs"] {
            #expect(RootfsImage.archiveKind(forFilename: name) == nil, "\(name)")
            #expect(RootfsImage.validatedFilename(name) == name, "\(name)")
        }
    }

    @Test
    func overlayNamingStripsTheFullSuffix() {
        #expect(RootfsImage.guestBaseName(forFilename: "fedora.tar.xz") == "fedora")
        #expect(
            RootfsImage.guestBaseName(forFilename: "app.docker.tar.gz") == "app"
        )
        #expect(
            RootfsImage.guestBaseName(forFilename: "fedora-45.minimal.tar.gz")
                == "fedora-45.minimal"
        )
        #expect(RootfsImage.guestBaseName(forFilename: "FEDORA.TAR.XZ") == "FEDORA")
        #expect(
            RootfsImage.guestBaseName(forFilename: "app.docker.tar") == "app"
        )
        #expect(RootfsImage.guestBaseName(forFilename: "kde.erofs") == "kde")
        #expect(RootfsImage.guestBaseName(forFilename: "alpine") == "alpine")

        #expect(
            OverlayDisk.filename(forRootfs: "fedora.tar.xz")
                == "fedora.overlay.ext4"
        )
        #expect(
            OverlayDisk.filename(forRootfs: "app.docker.tar")
                == "app.overlay.ext4"
        )
        // Unchanged for plain images, so existing overlays stay attached.
        #expect(
            OverlayDisk.filename(forRootfs: "alpine.ext4")
                == "alpine.overlay.ext4"
        )
        // Known collision, pinned so it is a decision and not a surprise:
        // the same stem in two archive formats shares one overlay, and
        // guest-init unpacks only into an overlay without its marker, so
        // the second format would boot the first one's unpacked tree.
        // Rename one guest if both must coexist.
        #expect(
            OverlayDisk.filename(forRootfs: "fedora.tar.gz")
                == OverlayDisk.filename(forRootfs: "fedora.tar.xz")
        )
    }

    @Test
    func bootMenuLabelsArchiveGuests() {
        let tar = BootMenuEntry(
            name: "fedora.tar.xz", kind: .tarRootfs, sizeBytes: 1024,
            modified: nil
        )
        let docker = BootMenuEntry(
            name: "app.docker.tar.gz", kind: .dockerArchive, sizeBytes: 2048,
            modified: nil
        )
        // See the header note: menu.patch has no isBootable hunk, so
        // these two expectations are what will catch that gap.
        #expect(tar.isBootable)
        #expect(docker.isBootable)
        #expect(tar.systemImage == "archivebox")
        #expect(docker.systemImage == "shippingbox.fill")
        #expect(tar.detail.hasPrefix("Tar rootfs · "))
        #expect(docker.detail.hasPrefix("Docker archive · "))
    }

    @Test
    func sparseEntryShowsRealOnDiskUsage() {
        // An 8 GiB overlay with 100 MiB written must not read as 8 GiB
        // used; the virtual size stays as the capacity after "of".
        let overlay = BootMenuEntry(
            name: "debian.overlay.ext4", kind: .overlay,
            sizeBytes: 8 * 1024 * 1024 * 1024,
            allocatedSizeBytes: 100 * 1024 * 1024, modified: nil
        )
        #expect(overlay.onDiskBytes == 100 * 1024 * 1024)
        #expect(overlay.detail.contains("on disk of"))
        let plain = BootMenuEntry(
            name: "alpine.ext4", kind: .image, sizeBytes: 1024,
            modified: nil
        )
        #expect(plain.onDiskBytes == 1024)
        #expect(plain.detail.contains("on disk"))
        #expect(!plain.detail.contains("on disk of"))
    }

    @Test
    func enumerationAndMenuListArchiveGuestsOnly() throws {
        let manager = FileManager.default
        let directory = try makeScratchDirectory("archive-guests")
        defer { try? manager.removeItem(at: directory) }
        for name in [
            "fedora.tar.xz", "app.docker.tar.gz", "alpine.ext4",
            "fedora.overlay.ext4", "notes.gz", "rootfs.xz",
        ] {
            #expect(
                manager.createFile(
                    atPath: directory.appendingPathComponent(name).path,
                    contents: Data()
                )
            )
        }
        // A directory with an archive name is not a guest.
        try manager.createDirectory(
            at: directory.appendingPathComponent("folder.tar"),
            withIntermediateDirectories: false
        )

        #expect(
            RootfsImage.availableFilenames(in: directory) == [
                "alpine.ext4", "app.docker.tar.gz", "fedora.tar.xz",
            ]
        )
        let entries = BootMenuView.entries(in: directory)
        let kinds = Dictionary(
            uniqueKeysWithValues: entries.map { ($0.name, $0.kind) }
        )
        #expect(kinds["fedora.tar.xz"] == .tarRootfs)
        #expect(kinds["app.docker.tar.gz"] == .dockerArchive)
        #expect(kinds["alpine.ext4"] == .image)
        #expect(kinds["fedora.overlay.ext4"] == .overlay)
        #expect(kinds["notes.gz"] == nil)
        #expect(kinds["rootfs.xz"] == nil)
        #expect(kinds["folder.tar"] == nil)

        // An archive resolves as a Linux image guest; the runtime and
        // guest-init pieces key the unpack off the filename suffix.
        let selection = try #require(
            RootfsImage.selection(named: "fedora.tar.xz", in: directory)
        )
        guard case let .image(url, flavor) = selection else {
            Issue.record("archive guest did not resolve as an image")
            return
        }
        #expect(url.lastPathComponent == "fedora.tar.xz")
        #expect(flavor == .linux)
    }
}
