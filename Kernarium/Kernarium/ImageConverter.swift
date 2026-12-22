// SPDX-License-Identifier: GPL-2.0-or-later

import Compression
import Foundation

/// One-click conversion of a user-picked image into a rootfs image Kernarium
/// can boot from Documents. Pure Swift (Foundation + Compression): ISO 9660,
/// qcow2 and raw disk images are unpacked by carving out the Linux root
/// filesystem they carry — an ext2/3/4 partition becomes `.ext4`, a live
/// ISO's squashfs becomes `.squashfs` — and `.erofs`/`.ext4`/`.squashfs`
/// inputs are validated and copied. Tar rootfs archives (`.tar`,
/// `.tar.gz`, `.tar.xz`) and `docker save` archives are validated by
/// `TarRootfs` and copied verbatim as `.tar[.gz|.xz]` /
/// `.docker.tar[.gz|.xz]` guests for the guest `/init` to unpack (the
/// sandbox cannot preserve owners/modes); xz/gzip-wrapped disk images
/// (`.raw.xz`, `.iso.gz`, …) are decompressed to a temp file and then
/// converted as the image inside. Everything streams in chunks; images
/// are gigabytes and are never loaded whole, and every conversion
/// checks free space for its peak (temp + output) before writing.
enum ImageConverter {
    enum ConversionError: LocalizedError {
        case unreadable(String)
        case unsupported(String)
        case noRootFilesystem(String)
        case corrupt(String)
        /// Peak additional bytes the conversion needs vs. what the
        /// volume reports available for important usage.
        case insufficientSpace(needed: UInt64, available: UInt64)

        var errorDescription: String? {
            switch self {
            case .unreadable(let detail):
                "Could not read the selected file: \(detail)"
            case .unsupported(let detail):
                "This image is not supported: \(detail)"
            case .noRootFilesystem(let detail):
                "No Linux root filesystem found: \(detail)"
            case .corrupt(let detail):
                "The image appears damaged: \(detail)"
            case .insufficientSpace(let needed, let available):
                "Not enough free space to convert: this needs about "
                    + "\(ImageConverter.formatGB(needed)) free, but only "
                    + "\(ImageConverter.formatGB(available)) is "
                    + "available. Free up space and try again."
            }
        }
    }

    /// Converts `source` into Documents and returns the output filename.
    /// `progress` reports 0...1 with a stage description.
    static func convert(
        source: URL,
        documents: URL,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> String {
        let scoped = source.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                source.stopAccessingSecurityScopedResource()
            }
        }
        return try await Task.detached(priority: .userInitiated) {
            try convertSync(
                source: source, documents: documents, progress: progress)
        }.value
    }

    // MARK: - Dispatch

    /// `baseOverride`/`depth` are for re-dispatching on a decompressed
    /// temp file: the guest keeps the picked file's name, and wrapping
    /// is capped so a doubly-wrapped image cannot recurse forever.
    private static func convertSync(
        source: URL,
        documents: URL,
        progress: @escaping @Sendable (Double, String) -> Void,
        baseOverride: String? = nil,
        depth: Int = 0
    ) throws -> String {
        let reader = try Reader(url: source)
        let base = baseOverride ?? baseName(for: source)
        progress(0.02, "Reading image…")

        if reader.hasMagic([0x51, 0x46, 0x49, 0xFB], at: 0) {  // QFI\xfb
            // Peak: the unpacked raw temp (worst case its full virtual
            // size; sparse holes may use less) plus the carved output,
            // which cannot exceed the virtual size.
            if let header = reader.read(at: 0, count: 32) {
                let virtualSize = header.uint64BE(at: 24)
                try ensureFreeSpace(
                    needed: saturatingDouble(virtualSize), in: documents)
            }
            let raw = try unpackQcow2(reader: reader, documents: documents,
                                      progress: progress)
            defer { try? FileManager.default.removeItem(at: raw) }
            return try carveDiskImage(
                reader: try Reader(url: raw), base: base,
                documents: documents, progress: progress)
        }
        // Tar family before ISO/carve: a tar's first header is not a
        // partition table, and a wrapped disk image must be unwrapped
        // before any magic check on its contents can work.
        if let format = TarRootfs.detect(source: source) {
            let inner = try mapTarError {
                try TarRootfs.firstDecompressedBytes(
                    source: source, format: format, count: 64 << 10)
            }
            if TarRootfs.isTarHeader(inner) {
                return try convertTar(
                    source: source, reader: reader, format: format,
                    base: base, documents: documents, progress: progress)
            }
            guard format != .plain, depth < 2 else {
                throw ConversionError.unsupported(
                    "nested compressed images. Decompress the file "
                        + "once and pick the result.")
            }
            return try convertWrappedDisk(
                source: source, reader: reader, format: format, base: base,
                documents: documents, progress: progress, depth: depth)
        }
        if reader.hasMagic([0xE2, 0xE1, 0xF5, 0xE0], at: 1024) {  // EROFS
            return try copyWhole(
                reader: reader, base: base, extension: "erofs",
                documents: documents, progress: progress)
        }
        if reader.hasMagic([0x68, 0x73, 0x71, 0x73], at: 0) {  // hsqs
            return try copyWhole(
                reader: reader, base: base, extension: "squashfs",
                documents: documents, progress: progress)
        }
        // An isohybrid ISO is also a partitioned disk; prefer a real ext
        // root partition when one exists, else read it as ISO 9660.
        let isISO = reader.hasMagic(Array("CD001".utf8), at: 32769)
        if !isISO || hasExtPartition(reader: reader) {
            do {
                return try carveDiskImage(
                    reader: reader, base: base, documents: documents,
                    progress: progress)
            } catch ConversionError.noRootFilesystem where isISO {
                // Fall through to the ISO 9660 reader.
            }
        }
        if isISO {
            return try extractISO(
                reader: reader, base: base, documents: documents,
                progress: progress)
        }
        throw ConversionError.unsupported(
            "unrecognized format. Pick an ISO, qcow2, raw disk image, "
                + "an .erofs/.ext4/.squashfs rootfs, a tar rootfs "
                + "(.tar/.tar.gz/.tar.xz), a docker save archive, or an "
                + "xz/gzip-wrapped disk image.")
    }

    // MARK: - Tar rootfs / docker archives

    /// Validates a tar rootfs or docker save archive, then copies it
    /// verbatim into Documents as a `.tar[.gz|.xz]` /
    /// `.docker.tar[.gz|.xz]` guest. Extraction happens in the guest on
    /// first boot, where it runs as root and metadata survives.
    private static func convertTar(
        source: URL,
        reader: Reader,
        format: TarRootfs.Format,
        base: String,
        documents: URL,
        progress: @escaping @Sendable (Double, String) -> Void
    ) throws -> String {
        // Peak additional space is the copy itself: the source is
        // already on disk (wherever the picker found it) and is not
        // counted again. The guest overlay that later holds the
        // unpacked tree is a separate per-guest file, sized at boot
        // time, so unpackedBytes is reported, not prechecked here.
        try ensureFreeSpace(needed: reader.size, in: documents)
        let info = try mapTarError {
            try TarRootfs.validate(source: source, format: format) {
                fraction, stage in
                progress(0.02 + 0.48 * fraction, stage)
            }
        }
        let ext =
            info.kind == .docker
            ? format.dockerFileExtension : format.fileExtension
        let filename = try copyWhole(
            reader: reader, base: base, extension: ext,
            documents: documents, progress: progress,
            progressRange: (0.5, 0.99))
        progress(
            1,
            "Done — unpacks to \(formatGB(info.unpackedBytes)) "
                + "on first boot")
        return filename
    }

    /// Decompresses an xz/gzip-wrapped disk image (`.raw.xz`,
    /// `.iso.xz`, `.qcow2.gz`, …) to a temp raw file in
    /// `Documents/temp`, then converts the image inside. The temp file
    /// is always removed, success or failure.
    private static func convertWrappedDisk(
        source: URL,
        reader: Reader,
        format: TarRootfs.Format,
        base: String,
        documents: URL,
        progress: @escaping @Sendable (Double, String) -> Void,
        depth: Int
    ) throws -> String {
        // Decompressed size: exact from the xz index when available.
        // Gzip only stores the size modulo 4 GiB, so fall back to a
        // 4x heuristic; either way the during-write guard below aborts
        // cleanly if the real size outgrows the volume. Peak is the
        // temp file plus the converted output (no larger than the
        // decompressed image).
        let estimate: UInt64
        switch format {
        case .xz:
            estimate =
                TarRootfs.xzUncompressedSize(source: source)
                ?? saturatingMultiply(reader.size, 4)
        case .gzip, .plain:
            estimate = saturatingMultiply(reader.size, 4)
        }
        try ensureFreeSpace(
            needed: saturatingDouble(estimate), in: documents)

        let temp = try makeTempURL(documents: documents, extension: "raw")
        defer { try? FileManager.default.removeItem(at: temp) }
        guard FileManager.default.createFile(atPath: temp.path, contents: nil)
        else {
            throw ConversionError.unreadable("cannot create a temporary file.")
        }
        _ = try mapTarError {
            try TarRootfs.decompressToFile(
                source: source, format: format, destination: temp,
                progress: { fraction, stage in
                    progress(0.02 + 0.48 * fraction, stage)
                },
                guard: { written in
                    // Reserve room for the output still to come (at
                    // most the decompressed size) on top of the temp
                    // bytes already written.
                    if let available = availableBytes(in: documents),
                        available < written
                    {
                        throw ConversionError.insufficientSpace(
                            needed: saturatingDouble(written),
                            available: available + written)
                    }
                })
        }
        return try convertSync(
            source: temp, documents: documents,
            progress: { fraction, stage in
                progress(0.5 + 0.5 * fraction, stage)
            },
            baseOverride: base, depth: depth + 1)
    }

    /// Maps `TarRootfs` failures onto the converter's error type so the
    /// UI shows one consistent set of messages.
    private static func mapTarError<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as TarRootfs.TarError {
            switch error {
            case .corrupt(let detail):
                throw ConversionError.corrupt(detail)
            case .unsupported(let detail):
                throw ConversionError.unsupported(detail)
            case .unsafePath(let detail):
                throw ConversionError.unsupported(
                    "the tar contains an unsafe path: \(detail)")
            case .noInit(let detail):
                throw ConversionError.noRootFilesystem(detail)
            }
        }
    }

    // MARK: - Free space

    /// Bytes the volume reports available for important usage, or nil
    /// when the volume does not report it (then checks are skipped
    /// rather than blocking conversion on a guess).
    private static func availableBytes(in documents: URL) -> UInt64? {
        let values = try? documents.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ])
        if let important = values?.volumeAvailableCapacityForImportantUsage {
            return UInt64(max(important, 0))
        }
        if let capacity = values?.volumeAvailableCapacity {
            return UInt64(max(capacity, 0))
        }
        return nil
    }

    /// Fails before writing when the conversion's peak additional
    /// bytes exceed the available space. `needed` counts only new
    /// bytes (temp + output); the picked source already occupies its
    /// space wherever it lives, including when it is already in
    /// Documents, so it is never counted.
    private static func ensureFreeSpace(
        needed: UInt64, in documents: URL
    ) throws {
        guard let available = availableBytes(in: documents) else { return }
        guard needed <= available else {
            throw ConversionError.insufficientSpace(
                needed: needed, available: available)
        }
    }

    private static func saturatingDouble(_ value: UInt64) -> UInt64 {
        value > UInt64.max / 2 ? UInt64.max : value * 2
    }

    private static func saturatingMultiply(
        _ value: UInt64, _ factor: UInt64
    ) -> UInt64 {
        let (result, overflow) = value.multipliedReportingOverflow(by: factor)
        return overflow ? UInt64.max : result
    }

    /// Decimal gigabytes with one decimal, for space messages.
    static func formatGB(_ bytes: UInt64) -> String {
        let gigabytes = Double(bytes) / 1_000_000_000
        return String(format: "%.1f GB", gigabytes)
    }

    /// A fresh temp file URL under `Documents/temp`, on the same volume
    /// the free-space checks measure (unlike the system temp directory,
    /// whose volume accounting is opaque).
    private static func makeTempURL(
        documents: URL, extension ext: String
    ) throws -> URL {
        let directory = documents.appendingPathComponent(
            "temp", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
        } catch {
            throw ConversionError.unreadable(
                "cannot create Documents/temp: "
                    + error.localizedDescription)
        }
        return directory.appendingPathComponent(
            "kernarium-convert-\(UUID().uuidString).\(ext)")
    }

    // MARK: - Raw disk images

    private struct Partition {
        var offset: UInt64
        var size: UInt64
        var isLinux: Bool
    }

    private static func partitions(reader: Reader) -> [Partition] {
        if let gpt = gptPartitions(reader: reader) {
            return gpt
        }
        return mbrPartitions(reader: reader)
    }

    private static let linuxGPTTypes: Set<String> = [
        "0FC63DAF-8483-4772-8E79-3D69D8477DE4",  // Linux filesystem
        "B921B045-1DF0-41C3-AF44-4C6F280D3FAE",  // root (arm64)
        "4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709",  // root (x86_64)
        "44479540-F297-41B2-9AF7-D131D5F0458A",  // root (arm32)
        "69DAD710-2CE4-4E3C-B16C-21A1D49ABED3",  // root (x86)
    ]

    private static func gptPartitions(reader: Reader) -> [Partition]? {
        guard let header = reader.read(at: 512, count: 92),
            Array(header[0..<8]) == Array("EFI PART".utf8)
        else { return nil }
        let entriesLBA = header.uint64LE(at: 72)
        let entryCount = Int(header.uint32LE(at: 80))
        let entrySize = Int(header.uint32LE(at: 84))
        guard entryCount > 0, entryCount <= 1024,
            entrySize >= 128, entrySize <= 4096
        else { return nil }
        var result: [Partition] = []
        for index in 0..<entryCount {
            guard
                let entry = reader.read(
                    at: entriesLBA * 512 + UInt64(index * entrySize),
                    count: 56)
            else { break }
            if entry[0..<16].allSatisfy({ $0 == 0 }) {
                continue
            }
            let firstLBA = entry.uint64LE(at: 32)
            let lastLBA = entry.uint64LE(at: 40)
            guard lastLBA >= firstLBA else { continue }
            result.append(
                Partition(
                    offset: firstLBA * 512,
                    size: (lastLBA - firstLBA + 1) * 512,
                    isLinux: linuxGPTTypes.contains(guidString(entry[0..<16]))))
        }
        return result.isEmpty ? nil : result
    }

    private static func mbrPartitions(reader: Reader) -> [Partition] {
        guard let sector = reader.read(at: 0, count: 512),
            sector[510] == 0x55, sector[511] == 0xAA
        else { return [] }
        var result: [Partition] = []
        for index in 0..<4 {
            let base = 446 + index * 16
            let type = sector[base + 4]
            let firstLBA = sector.uint32LE(at: base + 8)
            let sectors = sector.uint32LE(at: base + 12)
            guard type != 0, type != 0xEE, sectors > 0 else { continue }
            result.append(
                Partition(
                    offset: UInt64(firstLBA) * 512,
                    size: UInt64(sectors) * 512,
                    isLinux: type == 0x83))
        }
        return result
    }

    private static func isExtFilesystem(reader: Reader, at offset: UInt64) -> Bool {
        reader.hasMagic([0x53, 0xEF], at: offset + 1080)
    }

    private static func hasExtPartition(reader: Reader) -> Bool {
        partitions(reader: reader).contains {
            isExtFilesystem(reader: reader, at: $0.offset)
        }
    }

    private static func carveDiskImage(
        reader: Reader,
        base: String,
        documents: URL,
        progress: @escaping @Sendable (Double, String) -> Void
    ) throws -> String {
        let parts = partitions(reader: reader)
        if parts.isEmpty {
            guard isExtFilesystem(reader: reader, at: 0) else {
                throw ConversionError.noRootFilesystem(
                    "no partition table and not an ext2/3/4 filesystem.")
            }
            return try copyWhole(
                reader: reader, base: base, extension: "ext4",
                documents: documents, progress: progress)
        }
        let extParts = parts.filter {
            isExtFilesystem(reader: reader, at: $0.offset)
        }
        guard !extParts.isEmpty else {
            throw ConversionError.noRootFilesystem(
                "the disk has no ext2/3/4 partition to boot. "
                    + "Btrfs/XFS-only images cannot be converted in-app.")
        }
        // Largest Linux-typed ext partition; fall back to largest ext one.
        let linux = extParts.filter(\.isLinux)
        let chosen = (linux.isEmpty ? extParts : linux)
            .max(by: { $0.size < $1.size })!
        progress(0.05, "Extracting root partition…")
        return try copyRange(
            reader: reader, offset: chosen.offset, size: chosen.size,
            base: base, extension: "ext4", documents: documents,
            progress: progress)
    }

    // MARK: - qcow2

    /// Unpacks qcow2 to a temporary raw file and returns its URL.
    private static func unpackQcow2(
        reader: Reader,
        documents: URL,
        progress: @escaping @Sendable (Double, String) -> Void
    ) throws -> URL {
        guard let header = reader.read(at: 0, count: 104) else {
            throw ConversionError.corrupt("qcow2 header is truncated.")
        }
        let version = header.uint32BE(at: 4)
        guard version == 2 || version == 3 else {
            throw ConversionError.unsupported("qcow2 version \(version).")
        }
        let backingOffset = header.uint64BE(at: 8)
        let backingSize = header.uint32BE(at: 16)
        if backingOffset != 0 || backingSize != 0 {
            throw ConversionError.unsupported(
                "qcow2 with a backing file. Flatten it first "
                    + "(qemu-img convert -O qcow2) and pick the result.")
        }
        let clusterBits = Int(header.uint32BE(at: 20))
        guard (9...21).contains(clusterBits) else {
            throw ConversionError.corrupt("qcow2 cluster size is invalid.")
        }
        let virtualSize = header.uint64BE(at: 24)
        let cryptMethod = header.uint32BE(at: 32)
        guard cryptMethod == 0 else {
            throw ConversionError.unsupported("encrypted qcow2 images.")
        }
        let l1Size = Int(header.uint32BE(at: 36))
        let l1Offset = header.uint64BE(at: 40)
        if version == 3 {
            let incompatible = header.uint64BE(at: 72)
            if incompatible & 0b100 != 0 {
                throw ConversionError.unsupported(
                    "qcow2 with an external data file.")
            }
            if incompatible & 0b10000 != 0 {
                throw ConversionError.unsupported(
                    "qcow2 with extended L2 entries.")
            }
            if incompatible & ~UInt64(0b1011) != 0 {
                throw ConversionError.unsupported(
                    "qcow2 with unknown incompatible features.")
            }
        }
        let clusterSize = UInt64(1) << UInt64(clusterBits)
        let l2Entries = Int(clusterSize / 8)
        let l2Coverage = clusterSize * UInt64(l2Entries)

        // Temp raw lives in Documents/temp so the free-space precheck
        // in the dispatch measures the volume it actually lands on.
        let raw = try makeTempURL(documents: documents, extension: "raw")
        guard FileManager.default.createFile(atPath: raw.path, contents: nil)
        else {
            throw ConversionError.unreadable("cannot create a temporary file.")
        }
        // The caller removes the temp on success; a failed unpack must
        // not leave a partial raw behind in Documents/temp.
        var unpacked = false
        defer {
            if !unpacked {
                try? FileManager.default.removeItem(at: raw)
            }
        }
        let out: FileHandle
        do {
            out = try FileHandle(forWritingTo: raw)
        } catch {
            throw ConversionError.unreadable(error.localizedDescription)
        }
        defer { try? out.close() }
        // Sparse-truncate to virtual size; unwritten clusters stay holes.
        try out.truncate(atOffset: virtualSize)

        progress(0.05, "Unpacking qcow2…")
        let zeroCluster = Data(count: Int(clusterSize))
        for l1Index in 0..<l1Size {
            guard
                let l1Data = reader.read(
                    at: l1Offset + UInt64(l1Index) * 8, count: 8)
            else { break }
            let l2Offset = l1Data.uint64BE(at: 0) & 0x00FF_FFFF_FFFF_FE00
            if l2Offset == 0 {
                continue
            }
            guard let l2 = reader.read(at: l2Offset, count: Int(clusterSize))
            else {
                throw ConversionError.corrupt("qcow2 L2 table is truncated.")
            }
            for l2Index in 0..<l2Entries {
                let guestOffset =
                    UInt64(l1Index) * l2Coverage
                    + UInt64(l2Index) * clusterSize
                if guestOffset >= virtualSize {
                    break
                }
                let entry = l2.uint64BE(at: l2Index * 8)
                if entry == 0 {
                    continue  // unallocated: sparse zero
                }
                let writeSize = Int(min(clusterSize, virtualSize - guestOffset))
                try out.seek(toOffset: guestOffset)
                if entry & (1 << 62) != 0 {
                    let data = try decompressCluster(
                        reader: reader, entry: entry,
                        clusterBits: clusterBits,
                        clusterSize: Int(clusterSize))
                    try out.write(contentsOf: data.prefix(writeSize))
                } else if entry & 1 != 0 {
                    try out.write(contentsOf: zeroCluster.prefix(writeSize))
                } else {
                    let hostOffset = entry & 0x00FF_FFFF_FFFF_FE00
                    guard
                        let data = reader.read(
                            at: hostOffset, count: writeSize)
                    else {
                        throw ConversionError.corrupt(
                            "qcow2 data cluster is truncated.")
                    }
                    try out.write(contentsOf: data)
                }
            }
            if l1Size > 0 {
                progress(
                    0.05 + 0.45 * Double(l1Index + 1) / Double(l1Size),
                    "Unpacking qcow2…")
            }
        }
        try out.synchronize()
        unpacked = true
        return raw
    }

    private static func decompressCluster(
        reader: Reader,
        entry: UInt64,
        clusterBits: Int,
        clusterSize: Int
    ) throws -> Data {
        // Compressed cluster descriptor (qcow2 spec): the top bits hold the
        // additional sector count, the low bits the host offset.
        let x = 62 - (clusterBits - 8)
        let sectorMask = (UInt64(1) << UInt64(clusterBits - 8)) - 1
        let nbSectors = Int((entry >> UInt64(x)) & sectorMask) + 1
        let hostOffset = entry & ((UInt64(1) << UInt64(x)) - 1)
        let compressedSize = nbSectors * 512 - Int(hostOffset & 511)
        guard compressedSize > 0,
            let compressed = reader.read(at: hostOffset, count: compressedSize)
        else {
            throw ConversionError.corrupt(
                "qcow2 compressed cluster is truncated.")
        }
        var destination = Data(count: clusterSize)
        let written = destination.withUnsafeMutableBytes { dst in
            compressed.withUnsafeBytes { src in
                compression_decode_buffer(
                    dst.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    clusterSize,
                    src.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    compressed.count,
                    nil,
                    COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else {
            throw ConversionError.corrupt(
                "qcow2 compressed cluster does not inflate "
                    + "(only zlib-compressed qcow2 is supported).")
        }
        if written < clusterSize {
            destination.replaceSubrange(
                written..<clusterSize,
                with: Data(count: clusterSize - written))
        }
        return destination
    }

    // MARK: - ISO 9660

    private struct ISOFile {
        var path: String
        var extent: UInt64
        var size: UInt64
    }

    private static let liveRootfsPaths = [
        "casper/filesystem.squashfs",
        "live/filesystem.squashfs",
        "liveos/squashfs.img",
        "filesystem.squashfs",
        "rootfs.squashfs",
        "squashfs.img",
    ]

    private static func extractISO(
        reader: Reader,
        base: String,
        documents: URL,
        progress: @escaping @Sendable (Double, String) -> Void
    ) throws -> String {
        progress(0.05, "Reading ISO…")
        let files = try isoFiles(reader: reader)
        var chosen: ISOFile?
        for candidate in liveRootfsPaths {
            chosen = files.first {
                $0.path.lowercased() == candidate
                    || $0.path.lowercased().hasSuffix("/" + candidate)
            }
            if chosen != nil { break }
        }
        if chosen == nil {
            chosen = files.first {
                $0.path.lowercased().hasSuffix("airootfs.sfs")
            }
        }
        if chosen == nil {
            // Largest file carrying squashfs magic anywhere in the tree.
            chosen = files
                .filter { reader.hasMagic([0x68, 0x73, 0x71, 0x73],
                                           at: $0.extent * 2048) }
                .max(by: { $0.size < $1.size })
        }
        guard let file = chosen else {
            throw ConversionError.noRootFilesystem(
                "this ISO carries no live squashfs rootfs "
                    + "(installer-only images cannot be converted).")
        }
        guard reader.hasMagic([0x68, 0x73, 0x71, 0x73],
                              at: file.extent * 2048)
        else {
            throw ConversionError.corrupt(
                "\(file.path) is not a squashfs image.")
        }
        progress(0.1, "Extracting \(file.path)…")
        return try copyRange(
            reader: reader, offset: file.extent * 2048, size: file.size,
            base: base, extension: "squashfs", documents: documents,
            progress: progress)
    }

    /// Walks the ISO 9660 tree, preferring a Joliet supplementary volume
    /// descriptor for real filenames when one is present.
    private static func isoFiles(reader: Reader) throws -> [ISOFile] {
        var primary: (extent: UInt64, size: UInt64, joliet: Bool)?
        var supplementary: (extent: UInt64, size: UInt64, joliet: Bool)?
        for sector in 16..<64 {
            guard let descriptor = reader.read(
                at: UInt64(sector) * 2048, count: 2048),
                Array(descriptor[1..<6]) == Array("CD001".utf8)
            else { break }
            let type = descriptor[0]
            if type == 255 { break }
            // Root directory record sits at offset 156 in the descriptor.
            let root = Array(descriptor[156..<190])
            let extent = UInt64(root.uint32LE(at: 2))
            let size = UInt64(root.uint32LE(at: 10))
            if type == 1 {
                primary = (extent, size, false)
            } else if type == 2 {
                let escapes = descriptor[88..<120]
                let joliet = escapes.starts(with: [0x25, 0x2F])
                supplementary = (extent, size, joliet)
            }
        }
        guard let volume = supplementary ?? primary else {
            throw ConversionError.corrupt("no ISO 9660 volume descriptor.")
        }
        var files: [ISOFile] = []
        try walkISO(
            reader: reader, extent: volume.extent, size: volume.size,
            prefix: "", joliet: volume.joliet, depth: 0, into: &files)
        return files
    }

    private static func walkISO(
        reader: Reader,
        extent: UInt64,
        size: UInt64,
        prefix: String,
        joliet: Bool,
        depth: Int,
        into files: inout [ISOFile]
    ) throws {
        guard depth <= 16 else { return }
        var offset: UInt64 = 0
        while offset < size {
            let sectorRemaining = 2048 - (offset % 2048)
            guard
                let head = reader.read(
                    at: extent * 2048 + offset, count: 1)
            else { return }
            let recordLength = UInt64(head[0])
            if recordLength == 0 {
                offset += sectorRemaining
                continue
            }
            guard recordLength <= sectorRemaining, recordLength >= 34,
                let record = reader.read(
                    at: extent * 2048 + offset, count: Int(recordLength))
            else { return }
            offset += recordLength
            let fileExtent = UInt64(record.uint32LE(at: 2))
            let fileSize = UInt64(record.uint32LE(at: 10))
            let flags = record[25]
            let nameLength = Int(record[32])
            guard 33 + nameLength <= record.count else { continue }
            let rawName = Array(record[33..<(33 + nameLength)])
            if rawName == [0] || rawName == [1] {
                continue  // "." and ".."
            }
            var name: String
            if joliet {
                name = String(
                    decoding: stride(from: 0, to: rawName.count - 1, by: 2)
                        .map { UInt16(rawName[$0]) << 8 | UInt16(rawName[$0 + 1]) },
                    as: UTF16.self)
            } else {
                name = String(decoding: rawName, as: UTF8.self)
            }
            if let semicolon = name.lastIndex(of: ";") {
                name = String(name[..<semicolon])
            }
            if name.hasSuffix(".") {
                name.removeLast()
            }
            let path = prefix.isEmpty ? name : prefix + "/" + name
            if flags & 0x02 != 0 {
                try walkISO(
                    reader: reader, extent: fileExtent, size: fileSize,
                    prefix: path, joliet: joliet, depth: depth + 1,
                    into: &files)
            } else if flags & 0x80 == 0 {
                files.append(
                    ISOFile(path: path, extent: fileExtent, size: fileSize))
            }
        }
    }

    // MARK: - Copying out

    private static func copyWhole(
        reader: Reader,
        base: String,
        extension ext: String,
        documents: URL,
        progress: @escaping @Sendable (Double, String) -> Void,
        progressRange: (start: Double, end: Double) = (0.1, 1)
    ) throws -> String {
        try copyRange(
            reader: reader, offset: 0, size: reader.size, base: base,
            extension: ext, documents: documents, progress: progress,
            progressRange: progressRange)
    }

    private static func copyRange(
        reader: Reader,
        offset: UInt64,
        size: UInt64,
        base: String,
        extension ext: String,
        documents: URL,
        progress: @escaping @Sendable (Double, String) -> Void,
        progressRange: (start: Double, end: Double) = (0.1, 1)
    ) throws -> String {
        // Every output funnels through here, so this is the final
        // free-space gate. When a temp file already exists (qcow2 /
        // wrapped disk), its bytes are already deducted from the
        // available space, so checking the output size alone is the
        // correct remaining-peak check; the dispatch additionally
        // prechecks temp + output before creating the temp.
        try ensureFreeSpace(needed: size, in: documents)
        let filename = uniqueFilename(
            base: base, extension: ext, in: documents)
        let destination = documents.appendingPathComponent(filename)
        guard
            FileManager.default.createFile(
                atPath: destination.path, contents: nil)
        else {
            throw ConversionError.unreadable(
                "cannot create \(filename) in Documents.")
        }
        do {
            let out = try FileHandle(forWritingTo: destination)
            defer { try? out.close() }
            let chunk: UInt64 = 4 << 20
            var done: UInt64 = 0
            while done < size {
                let count = Int(min(chunk, size - done))
                guard let data = reader.read(at: offset + done, count: count)
                else {
                    throw ConversionError.corrupt("unexpected end of file.")
                }
                try out.write(contentsOf: data)
                done += UInt64(data.count)
                progress(
                    progressRange.start
                        + (progressRange.end - progressRange.start)
                        * Double(done) / Double(max(size, 1)),
                    "Writing \(filename)…")
            }
            try out.synchronize()
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        progress(progressRange.end, "Done")
        return filename
    }

    /// Guest base name for a picked file: compound extensions are
    /// stripped whole (`fedora.tar.xz` -> `fedora`, not `fedora.tar`;
    /// `disk.raw.xz` -> `disk`), anything else loses one extension.
    private static func baseName(for source: URL) -> String {
        let filename = source.lastPathComponent
        let lowered = filename.lowercased()
        let compoundSuffixes = [
            ".docker.tar.xz", ".docker.tar.gz", ".docker.tar",
            ".tar.xz", ".tar.gz", ".tar",
            ".raw.xz", ".img.xz", ".iso.xz", ".qcow2.xz", ".qcow.xz",
            ".raw.gz", ".img.gz", ".iso.gz", ".qcow2.gz", ".qcow.gz",
            ".xz", ".gz",
        ]
        for suffix in compoundSuffixes where lowered.hasSuffix(suffix) {
            return sanitizedBaseName(
                String(filename.dropLast(suffix.count)))
        }
        return sanitizedBaseName(
            source.deletingPathExtension().lastPathComponent)
    }

    private static func sanitizedBaseName(_ name: String) -> String {
        // Kernel command-line safe (see RootfsImage.namesOnKernelCommandLine).
        let cleaned = name.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar)
                || scalar == "." || scalar == "-" || scalar == "_"
            {
                return Character(scalar)
            }
            return "-"
        }
        let result = String(cleaned).trimmingCharacters(
            in: CharacterSet(charactersIn: "-."))
        return result.isEmpty ? "converted" : result
    }

    private static func uniqueFilename(
        base: String, extension ext: String, in documents: URL
    ) -> String {
        var candidate = "\(base).\(ext)"
        var suffix = 2
        while FileManager.default.fileExists(
            atPath: documents.appendingPathComponent(candidate).path)
        {
            candidate = "\(base)-\(suffix).\(ext)"
            suffix += 1
        }
        return candidate
    }

    private static func guidString(_ bytes: Data) -> String {
        let b = Array(bytes)
        func hex(_ range: Range<Int>, reversed: Bool) -> String {
            let slice = reversed ? Array(b[range].reversed()) : Array(b[range])
            return slice.map { String(format: "%02X", $0) }.joined()
        }
        return "\(hex(0..<4, reversed: true))-\(hex(4..<6, reversed: true))"
            + "-\(hex(6..<8, reversed: true))-\(hex(8..<10, reversed: false))"
            + "-\(hex(10..<16, reversed: false))"
    }
}

/// Random-access reader over the picked file.
private final class Reader {
    let size: UInt64
    private let handle: FileHandle

    init(url: URL) throws {
        do {
            handle = try FileHandle(forReadingFrom: url)
            size = try handle.seekToEnd()
            try handle.seek(toOffset: 0)
        } catch {
            throw ImageConverter.ConversionError.unreadable(
                error.localizedDescription)
        }
    }

    deinit {
        try? handle.close()
    }

    func read(at offset: UInt64, count: Int) -> Data? {
        guard offset < size, count > 0 else { return nil }
        do {
            try handle.seek(toOffset: offset)
            let data = try handle.read(upToCount: count) ?? Data()
            return data.count == count ? data : nil
        } catch {
            return nil
        }
    }

    func hasMagic(_ magic: [UInt8], at offset: UInt64) -> Bool {
        guard let data = read(at: offset, count: magic.count) else {
            return false
        }
        return Array(data) == magic
    }
}

private extension Data {
    func uint32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset]) | UInt32(self[offset + 1]) << 8
            | UInt32(self[offset + 2]) << 16 | UInt32(self[offset + 3]) << 24
    }

    func uint64LE(at offset: Int) -> UInt64 {
        UInt64(uint32LE(at: offset)) | UInt64(uint32LE(at: offset + 4)) << 32
    }

    func uint32BE(at offset: Int) -> UInt32 {
        UInt32(self[offset]) << 24 | UInt32(self[offset + 1]) << 16
            | UInt32(self[offset + 2]) << 8 | UInt32(self[offset + 3])
    }

    func uint64BE(at offset: Int) -> UInt64 {
        UInt64(uint32BE(at: offset)) << 32
            | UInt64(uint32BE(at: offset + 4))
    }
}

private extension Array where Element == UInt8 {
    func uint32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset]) | UInt32(self[offset + 1]) << 8
            | UInt32(self[offset + 2]) << 16 | UInt32(self[offset + 3]) << 24
    }

    func uint64LE(at: Int) -> UInt64 {
        UInt64(uint32LE(at: at)) | UInt64(uint32LE(at: at + 4)) << 32
    }
}
