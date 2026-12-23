// SPDX-License-Identifier: GPL-2.0-or-later

import Compression
import Foundation

/// Validation of tar rootfs archives (container/mini-rootfs `.tar`,
/// `.tar.gz`, `.tar.xz`) and `docker save` archives, for conversion into
/// bootable Kernarium guests.
///
/// The app sandbox cannot preserve owners, modes or setuid bits, so the
/// converter never extracts a tar itself: it stream-decompresses and
/// parses headers to prove the archive is a safe, bootable rootfs, then
/// copies the archive verbatim into Documents. The guest `/init` unpacks
/// it into its overlay on first boot as root (see NOTES.md in the
/// conversion-layer design for the guest-side contract), which preserves
/// metadata exactly.
///
/// Everything streams in bounded chunks; archives are never loaded whole.
/// The header/pax/gzip/xz-index parsers are pure functions over bytes so
/// they can be unit-tested without files or the Compression framework.
enum TarRootfs {
    /// Outer compression of the archive file.
    enum Format: Equatable {
        case plain
        case gzip
        case xz

        /// Guest filename extension for a plain rootfs tar.
        var fileExtension: String {
            switch self {
            case .plain: "tar"
            case .gzip: "tar.gz"
            case .xz: "tar.xz"
            }
        }

        /// Guest filename extension for a `docker save` archive. The
        /// `.docker.` infix is how the boot menu and runtime tell a
        /// layered archive (guest applies layers + whiteouts) from a
        /// single rootfs tar, while the trailing `.tar[.gz|.xz]` keeps
        /// the format visible to generic tools.
        var dockerFileExtension: String {
            "docker." + fileExtension
        }

        /// Value for `UML_BOOT_ROOT_FORMAT` in the guest boot parameters.
        var bootFormat: String {
            switch self {
            case .plain: "none"
            case .gzip: "gz"
            case .xz: "xz"
            }
        }
    }

    enum Kind: Equatable {
        /// A single rootfs tree (Fedora container base, Alpine
        /// mini-rootfs, …).
        case rootfs
        /// A `docker save` archive: `manifest.json` + layer tars +
        /// config JSON. The guest applies the layers in manifest order.
        case docker
    }

    struct Info {
        var kind: Kind
        var format: Format
        /// Real entries seen (pax/GNU-longname metadata excluded). For
        /// docker this is the sum over all layers.
        var entryCount: Int
        /// Sum of regular-file sizes: the unpacked tree size before
        /// whiteouts. For docker this is the sum over all layers, so it
        /// overstates the final tree when layers delete files; it is
        /// the right number for sizing the guest overlay upper bound.
        var unpackedBytes: UInt64
        /// Docker only: sum of the outer archive's regular-file sizes
        /// (layer tars + manifest + config). The guest stages the outer
        /// archive on the overlay before applying layers, so its peak
        /// upper usage is roughly `stagingBytes + unpackedBytes`.
        /// Zero for a plain rootfs tar.
        var stagingBytes: UInt64
        /// Docker layer count; 1 for a plain rootfs tar.
        var layerCount: Int
        /// Whiteout entries (`.wh.*`) seen across all layers.
        var whiteoutCount: Int
        /// The init candidate that makes the tree bootable, e.g.
        /// `sbin/init`. For docker this is a candidate still present
        /// after replaying every layer's additions and whiteouts.
        var initPath: String
    }

    enum TarError: LocalizedError {
        case corrupt(String)
        case unsupported(String)
        case unsafePath(String)
        case noInit(String)

        var errorDescription: String? {
            switch self {
            case .corrupt(let detail):
                "The tar archive appears damaged: \(detail)"
            case .unsupported(let detail):
                "This tar archive is not supported: \(detail)"
            case .unsafePath(let detail):
                "The tar archive contains an unsafe path: \(detail)"
            case .noInit(let detail):
                "No Linux root filesystem found: \(detail)"
            }
        }
    }

    /// Paths whose presence makes a tree bootable. Merged-`/usr`
    /// variants are included because `sbin`/`bin` may be symlinks into
    /// `usr` and only the real file appears in the archive.
    static let initCandidates: Set<String> = [
        "sbin/init",
        "usr/sbin/init",
        "usr/lib/systemd/systemd",
        "lib/systemd/systemd",
        "bin/sh",
        "usr/bin/sh",
    ]

    // MARK: - Detection

    /// Detects tar-family input by magic bytes: xz (`FD 37 7A 58 5A 00`),
    /// gzip (`1F 8B`), or a plain tar whose first header carries ustar
    /// magic and a valid checksum (the checksum requirement keeps a raw
    /// disk image that happens to contain "ustar" at offset 257 from
    /// being misread as a tar).
    ///
    /// For `.gzip`/`.xz` this only proves the outer compression; the
    /// caller peeks at the decompressed prefix with
    /// `firstDecompressedBytes` + `isTarHeader` to tell a tar from a
    /// wrapped disk image (`.raw.xz`, `.iso.gz`, …).
    static func detect(source: URL) -> Format? {
        guard let handle = try? FileHandle(forReadingFrom: source) else {
            return nil
        }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 512), !head.isEmpty
        else { return nil }
        let bytes = [UInt8](head)
        if bytes.starts(with: [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) {
            return .xz
        }
        if bytes.starts(with: [0x1F, 0x8B]) {
            return .gzip
        }
        if isTarHeader(head) {
            return .plain
        }
        return nil
    }

    /// True when `data` begins with a valid ustar header block. Pure.
    static func isTarHeader(_ data: Data) -> Bool {
        let block = [UInt8](data.prefix(512))
        guard block.count == 512 else { return false }
        // "ustar\0" (POSIX) or "ustar " (GNU).
        guard Array(block[257..<262]) == Array("ustar".utf8),
            block[262] == 0 || block[262] == 0x20
        else { return false }
        guard block[0] != 0 else { return false }  // non-empty name
        return headerChecksumValid(block)
    }

    /// Decompresses at most `count` bytes from the start of `source`
    /// (fewer at end of stream) without validating the rest. Used to
    /// classify wrapped images before committing to a path.
    static func firstDecompressedBytes(
        source: URL, format: Format, count: Int
    ) throws -> Data {
        let stream = try DecompressingTarSource(url: source, format: format)
        var result = Data()
        while result.count < count {
            let chunk = try stream.readUpTo(count - result.count)
            if chunk.isEmpty { break }
            result.append(chunk)
        }
        return result
    }

    // MARK: - Validation

    /// Stream-validates the archive at `source`: decompression must run
    /// cleanly to its end (gzip CRC/length and xz checks included),
    /// every header checksum must pass, no entry may escape the root
    /// (absolute or `..` paths, including hardlink targets), and the
    /// resulting tree must contain an init candidate. A `docker save`
    /// archive is recognised by a docker-shaped `manifest.json`; each
    /// layer it lists is then validated as a tar in its own right and
    /// init presence is replayed across layers in manifest order,
    /// applying whiteout deletions.
    ///
    /// `progress` reports 0...1 over the validation itself.
    static func validate(
        source: URL,
        format: Format,
        progress: @escaping @Sendable (Double, String) -> Void
    ) throws -> Info {
        // Pass 1: walk the outer archive. This is the whole validation
        // for a plain rootfs; for docker it inventories the outer
        // entries and captures manifest.json (which may appear after
        // the layers, so layers cannot be interpreted until it is read).
        let stream = try DecompressingTarSource(url: source, format: format)
        let reader = TarArchiveReader(source: stream)
        var manifestData: Data?
        var outerEntries: [String: (size: UInt64, isRegular: Bool)] = [:]
        var entryCount = 0
        var unpackedBytes: UInt64 = 0
        var whiteoutCount = 0
        var initPath: String?
        // Init candidates under one top-level directory, e.g. an LXC
        // image tarball wrapping the tree in `rootfs/` beside a
        // `metadata.yaml`. The guest hoists that directory on unpack.
        var prefixedInitPath: String?
        var prefixedInitPrefixes: Set<String> = []
        var sawOCILayout = false

        while let entry = try reader.nextEntry() {
            progress(
                0.5 * stream.inputFraction, "Validating tar rootfs…")
            guard let path = try normalizedPath(entry.path) else {
                try reader.skipEntryData()  // "." / "./" root entry
                continue
            }
            try validateEntry(entry, normalizedPath: path)
            entryCount += 1
            if entry.isRegular {
                unpackedBytes += entry.size
            }
            if whiteout(forNormalizedPath: path) != nil {
                whiteoutCount += 1
            }
            if path == "oci-layout" {
                sawOCILayout = true
            }
            outerEntries[path] = (entry.size, entry.isRegular)
            if path == "manifest.json", entry.isRegular {
                manifestData = try reader.captureEntryData(
                    limit: 16 << 20, what: "manifest.json")
                continue
            }
            if initCandidates.contains(path), !entry.isDirectory {
                initPath = path
            } else if !entry.isDirectory,
                let slash = path.firstIndex(of: "/"),
                initCandidates.contains(
                    String(path[path.index(after: slash)...]))
            {
                prefixedInitPrefixes.insert(String(path[..<slash]))
                if prefixedInitPath == nil {
                    prefixedInitPath = path
                }
            }
            try reader.skipEntryData()
        }
        try reader.drainSource()

        if let manifestData,
            let manifest = try parseDockerManifest(manifestData)
        {
            return try validateDocker(
                source: source, format: format, manifest: manifest,
                outerEntries: outerEntries, stagingBytes: unpackedBytes,
                progress: progress)
        }
        // A wrapped tree is bootable only when every init candidate
        // shares the one top-level prefix the guest will hoist.
        if initPath == nil, prefixedInitPrefixes.count == 1 {
            initPath = prefixedInitPath
        }
        if sawOCILayout, initPath == nil {
            throw TarError.unsupported(
                "this is an OCI image layout, not a docker save archive. "
                    + "Export it with `docker save` (or `podman save "
                    + "--format docker-archive`) and pick that file.")
        }
        guard let initPath else {
            if prefixedInitPrefixes.count > 1 {
                throw TarError.noInit(
                    "the tar wraps several possible root filesystems "
                        + "(\(prefixedInitPrefixes.sorted().joined(separator: ", "))); "
                        + "pick an archive holding a single one.")
            }
            throw TarError.noInit(
                "the tar has no /sbin/init, systemd or /bin/sh, so it "
                    + "is not a bootable root filesystem.")
        }
        progress(1, "Validating tar rootfs…")
        return Info(
            kind: .rootfs, format: format, entryCount: entryCount,
            unpackedBytes: unpackedBytes, stagingBytes: 0, layerCount: 1,
            whiteoutCount: whiteoutCount, initPath: initPath)
    }

    // MARK: - Docker archives

    struct DockerManifest {
        var configPath: String
        /// Layer entry paths in application order (base first).
        var layerPaths: [String]
    }

    /// Parses `manifest.json` from a `docker save` archive. Returns nil
    /// when the JSON is not docker-shaped at all (a rootfs may carry an
    /// unrelated `/manifest.json`); throws when it is docker-shaped but
    /// unusable. Pure.
    ///
    /// Layer and config paths are restricted to `[A-Za-z0-9._/-]`. Real
    /// docker-save paths (`<id>/layer.tar`, `blobs/sha256/<hex>`) always
    /// satisfy this, and the restriction is what lets the guest `/init`
    /// extract the layer list from the staged manifest with a simple,
    /// exact shell parser instead of a JSON implementation.
    static func parseDockerManifest(_ data: Data) throws -> DockerManifest? {
        guard
            let object = try? JSONSerialization.jsonObject(with: data),
            let array = object as? [Any],
            let first = array.first as? [String: Any],
            first["Layers"] != nil
        else { return nil }
        guard array.count == 1 else {
            throw TarError.unsupported(
                "the docker archive contains \(array.count) images. "
                    + "Save a single image (`docker save <image>`) and "
                    + "pick that file.")
        }
        guard let config = first["Config"] as? String,
            let layers = first["Layers"] as? [String],
            !layers.isEmpty
        else {
            throw TarError.corrupt(
                "manifest.json has no usable Config/Layers entries.")
        }
        func checkedPath(_ raw: String, what: String) throws -> String {
            guard let path = try normalizedPath(raw), path == raw,
                raw.utf8.allSatisfy({
                    (0x30...0x39).contains($0) || (0x41...0x5A).contains($0)
                        || (0x61...0x7A).contains($0)
                        || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D
                        || $0 == 0x2F
                })
            else {
                throw TarError.unsupported(
                    "manifest.json \(what) path \"\(raw)\" is not a plain "
                        + "relative path the guest can apply safely.")
            }
            return path
        }
        return DockerManifest(
            configPath: try checkedPath(config, what: "config"),
            layerPaths: try layers.map { try checkedPath($0, what: "layer") })
    }

    /// One init-relevant event inside a layer, replayed in manifest
    /// order to decide whether an init survives all layers. A final
    /// layer that merely adds an application must not be required to
    /// carry init itself, and a whiteout in a later layer must be able
    /// to remove an init from an earlier one.
    private enum InitEvent {
        case add(String)
        case delete(String)
        /// Opaque directory: every candidate under it from lower
        /// layers is hidden. Same-layer additions recorded after this
        /// event survive, matching the guest merge algorithm.
        case opaque(String)
    }

    private static func validateDocker(
        source: URL,
        format: Format,
        manifest: DockerManifest,
        outerEntries: [String: (size: UInt64, isRegular: Bool)],
        stagingBytes: UInt64,
        progress: @escaping @Sendable (Double, String) -> Void
    ) throws -> Info {
        for layer in manifest.layerPaths {
            guard let outer = outerEntries[layer], outer.isRegular,
                outer.size > 0
            else {
                throw TarError.corrupt(
                    "manifest.json lists layer \(layer), which is "
                        + "missing or empty in the archive.")
            }
        }
        guard outerEntries[manifest.configPath]?.isRegular == true else {
            throw TarError.corrupt(
                "manifest.json config \(manifest.configPath) is missing "
                    + "from the archive.")
        }

        // Pass 2: re-stream the outer archive and validate each layer
        // tar as it is encountered (outer order need not match layer
        // order). Init events are recorded per layer and replayed in
        // manifest order afterwards, so one extra decompression pass
        // suffices regardless of layer count.
        let stream = try DecompressingTarSource(url: source, format: format)
        let reader = TarArchiveReader(source: stream)
        let layerSet = Set(manifest.layerPaths)
        var eventsByLayer: [String: [InitEvent]] = [:]
        var entryCount = 0
        var unpackedBytes: UInt64 = 0
        var whiteoutCount = 0
        var configData: Data?

        while let entry = try reader.nextEntry() {
            progress(
                0.5 + 0.5 * stream.inputFraction,
                "Validating docker layers…")
            guard let path = try normalizedPath(entry.path) else {
                try reader.skipEntryData()
                continue
            }
            if path == manifest.configPath, entry.isRegular {
                configData = try reader.captureEntryData(
                    limit: 16 << 20, what: "image config")
                continue
            }
            guard layerSet.contains(path), entry.isRegular else {
                try reader.skipEntryData()
                continue
            }
            let layer = try validateLayer(
                reader: reader, layerPath: path)
            eventsByLayer[path] = layer.events
            entryCount += layer.entryCount
            unpackedBytes += layer.unpackedBytes
            whiteoutCount += layer.whiteoutCount
            // Any layer bytes the inner tar did not consume (padding)
            // are skipped by the next nextEntry()/drainSource() call.
        }
        try reader.drainSource()

        if let configData {
            try validateDockerConfig(configData)
        }
        var present: Set<String> = []
        for layer in manifest.layerPaths {
            for event in eventsByLayer[layer] ?? [] {
                switch event {
                case .add(let candidate):
                    present.insert(candidate)
                case .delete(let target):
                    present = present.filter {
                        $0 != target && !$0.hasPrefix(target + "/")
                    }
                case .opaque(let directory):
                    if directory.isEmpty {
                        present.removeAll()
                    } else {
                        present = present.filter {
                            $0 != directory
                                && !$0.hasPrefix(directory + "/")
                        }
                    }
                }
            }
        }
        guard let initPath = present.sorted().first else {
            throw TarError.noInit(
                "no /sbin/init, systemd or /bin/sh survives the docker "
                    + "layers, so the image has no bootable root "
                    + "filesystem (scratch/app-only images cannot boot).")
        }
        progress(1, "Validating docker layers…")
        return Info(
            kind: .docker, format: format, entryCount: entryCount,
            unpackedBytes: unpackedBytes, stagingBytes: stagingBytes,
            layerCount: manifest.layerPaths.count,
            whiteoutCount: whiteoutCount, initPath: initPath)
    }

    private static func validateLayer(
        reader: TarArchiveReader, layerPath: String
    ) throws -> (
        events: [InitEvent], entryCount: Int, unpackedBytes: UInt64,
        whiteoutCount: Int
    ) {
        let inner = TarArchiveReader(source: reader.entryDataSource())
        var events: [InitEvent] = []
        var entryCount = 0
        var unpackedBytes: UInt64 = 0
        var whiteoutCount = 0
        do {
            while let entry = try inner.nextEntry() {
                guard let path = try normalizedPath(entry.path) else {
                    try inner.skipEntryData()
                    continue
                }
                try validateEntry(entry, normalizedPath: path)
                entryCount += 1
                if entry.isRegular {
                    unpackedBytes += entry.size
                }
                if let whiteout = whiteout(forNormalizedPath: path) {
                    whiteoutCount += 1
                    switch whiteout {
                    case .delete(let target):
                        events.append(.delete(target))
                    case .opaque(let directory):
                        events.append(.opaque(directory))
                    }
                } else if initCandidates.contains(path),
                    !entry.isDirectory
                {
                    events.append(.add(path))
                }
                try inner.skipEntryData()
            }
            try inner.drainSource()
        } catch let error as TarError {
            // The common cause is a compressed or OCI blob layer where
            // docker save writes plain tar; name the layer either way.
            throw TarError.corrupt(
                "docker layer \(layerPath): \(error.errorDescription ?? "")")
        }
        return (events, entryCount, unpackedBytes, whiteoutCount)
    }

    /// Rejects images built for another architecture/OS when the config
    /// says so; a config without those fields is accepted.
    private static func validateDockerConfig(_ data: Data) throws {
        guard
            let object = try? JSONSerialization.jsonObject(with: data),
            let config = object as? [String: Any]
        else {
            throw TarError.corrupt("the docker image config is not JSON.")
        }
        if let architecture = config["architecture"] as? String,
            architecture != "arm64", architecture != "aarch64"
        {
            throw TarError.unsupported(
                "the docker image is built for \(architecture); "
                    + "Kernarium guests are arm64. Pull/save the arm64 "
                    + "variant of the image.")
        }
        if let os = config["os"] as? String, os != "linux" {
            throw TarError.unsupported(
                "the docker image is for \(os), not Linux.")
        }
    }

    // MARK: - Path safety

    /// Normalises an entry path to a root-relative form (`./usr/bin/`
    /// becomes `usr/bin`), returning nil for the root entry itself.
    /// Absolute paths and any `..` component are rejected outright —
    /// even `a/../b`, which would resolve inside the root — because the
    /// guest unpacks as root and strictness here is what makes that
    /// safe. Pure.
    static func normalizedPath(_ raw: String) throws -> String? {
        if raw.hasPrefix("/") {
            throw TarError.unsafePath("\"\(raw)\" is absolute.")
        }
        if raw.utf8.contains(0) {
            throw TarError.unsafePath("a path contains a NUL byte.")
        }
        var components: [String] = []
        for component in raw.split(separator: "/", omittingEmptySubsequences: true) {
            if component == ".." {
                throw TarError.unsafePath("\"\(raw)\" escapes the root.")
            }
            if component != "." {
                components.append(String(component))
            }
        }
        return components.isEmpty ? nil : components.joined(separator: "/")
    }

    enum Whiteout: Equatable {
        /// `.wh.<name>` in a directory deletes `<name>` from lower
        /// layers. Payload is the full target path.
        case delete(target: String)
        /// `.wh..wh..opq` hides everything lower layers put in the
        /// directory. Payload is the directory ("" for the root).
        case opaque(directory: String)
    }

    /// Classifies a normalised path as a docker whiteout, if it is one.
    /// Pure.
    static func whiteout(forNormalizedPath path: String) -> Whiteout? {
        let directory: String
        let name: String
        if let slash = path.lastIndex(of: "/") {
            directory = String(path[..<slash])
            name = String(path[path.index(after: slash)...])
        } else {
            directory = ""
            name = path
        }
        if name == ".wh..wh..opq" {
            return .opaque(directory: directory)
        }
        if name.hasPrefix(".wh."), name.count > 4 {
            let target = String(name.dropFirst(4))
            return .delete(
                target: directory.isEmpty ? target : directory + "/" + target)
        }
        return nil
    }

    private static func validateEntry(
        _ entry: TarArchiveReader.Entry, normalizedPath path: String
    ) throws {
        // A whiteout must not aim outside its directory: `.wh...` would
        // target ".." and `.wh..` would target ".".
        if case .delete(let target) = whiteout(forNormalizedPath: path) {
            let name = target.split(separator: "/").last.map(String.init)
            if name == "." || name == ".." || name == nil {
                throw TarError.unsafePath(
                    "whiteout \"\(path)\" has an invalid target.")
            }
        }
        // Hardlink targets are extracted by the guest as root, so they
        // get the same traversal rules as entry paths. Symlink targets
        // are unrestricted: absolute targets are normal in a rootfs and
        // are only interpreted inside the guest.
        if entry.isHardlink {
            guard try normalizedPath(entry.linkName) != nil else {
                throw TarError.unsafePath(
                    "hardlink \"\(path)\" has an empty target.")
            }
        }
    }
}

// MARK: - Pure header parsing (unit-testable, no I/O)

extension TarRootfs {
    struct Header {
        var name: String
        var size: UInt64
        var typeFlag: UInt8
        var linkName: String
        /// ustar prefix field; the full path is `prefix/name`.
        var prefix: String
    }

    /// Parses one 512-byte header block. Returns nil for the all-zero
    /// end-of-archive block. The header checksum (unsigned and signed
    /// variants) must verify; ustar magic is accepted but not required
    /// here (old v7 headers inside docker layers parse too) — plain-tar
    /// *detection* is stricter, see `isTarHeader`. Pure.
    static func parseHeader(_ block: [UInt8]) throws -> Header? {
        guard block.count == 512 else {
            throw TarError.corrupt("a tar header block is truncated.")
        }
        if block.allSatisfy({ $0 == 0 }) {
            return nil
        }
        guard headerChecksumValid(block) else {
            throw TarError.corrupt("a tar header checksum does not match.")
        }
        return Header(
            name: headerString(block, 0..<100),
            size: try headerNumber(block, 124..<136, field: "size"),
            typeFlag: block[156],
            linkName: headerString(block, 157..<257),
            prefix: headerString(block, 345..<500))
    }

    static func headerChecksumValid(_ block: [UInt8]) -> Bool {
        guard block.count == 512,
            let stored = try? headerNumber(block, 148..<156, field: "checksum")
        else { return false }
        var unsigned: UInt64 = 0
        var signed: Int64 = 0
        for (index, byte) in block.enumerated() {
            let value = (148..<156).contains(index) ? 0x20 : byte
            unsigned += UInt64(value)
            signed += Int64(Int8(bitPattern: value))
        }
        return stored == unsigned
            || (signed >= 0 && stored == UInt64(signed))
    }

    private static func headerString(
        _ block: [UInt8], _ range: Range<Int>
    ) -> String {
        let bytes = block[range].prefix { $0 != 0 }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Tar numeric field: octal ASCII (space/NUL padded), or base-256
    /// big-endian binary when the first byte's high bit is set (GNU
    /// extension for sizes that overflow octal). Pure.
    static func headerNumber(
        _ block: [UInt8], _ range: Range<Int>, field: String
    ) throws -> UInt64 {
        let bytes = Array(block[range])
        guard let first = bytes.first else { return 0 }
        if first & 0x80 != 0 {
            // Base-256: the marker bit is not part of the value. A set
            // 0x40 bit would mean a negative number, which no field we
            // read may be.
            guard first & 0x40 == 0 else {
                throw TarError.corrupt(
                    "a tar header \(field) field is negative.")
            }
            var value: UInt64 = UInt64(first & 0x3F)
            for byte in bytes.dropFirst() {
                guard value <= (UInt64.max - UInt64(byte)) >> 8 else {
                    throw TarError.corrupt(
                        "a tar header \(field) field overflows.")
                }
                value = (value << 8) | UInt64(byte)
            }
            return value
        }
        var value: UInt64 = 0
        var sawDigit = false
        for byte in bytes {
            if byte == 0x20 || byte == 0 {
                if sawDigit { break }
                continue
            }
            guard (0x30...0x37).contains(byte) else {
                throw TarError.corrupt(
                    "a tar header \(field) field is not octal.")
            }
            sawDigit = true
            value = (value << 3) | UInt64(byte - 0x30)
        }
        return value
    }

    /// Parses pax extended-header records (`<len> <key>=<value>\n`).
    /// Only `path`, `linkpath` and `size` affect validation; other
    /// records (xattrs, timestamps, …) are skipped, as the guest's
    /// BusyBox tar will skip or apply them. Pure.
    static func parsePaxRecords(
        _ data: Data
    ) throws -> (path: String?, linkPath: String?, size: UInt64?) {
        let bytes = [UInt8](data)
        var offset = 0
        var path: String?
        var linkPath: String?
        var size: UInt64?
        while offset < bytes.count {
            // Record length is decimal ASCII up to the first space and
            // includes its own digits, the space and the newline.
            var cursor = offset
            var length = 0
            while cursor < bytes.count, bytes[cursor] != 0x20 {
                guard (0x30...0x39).contains(bytes[cursor]) else {
                    throw TarError.corrupt("a pax record length is invalid.")
                }
                length = length * 10 + Int(bytes[cursor] - 0x30)
                cursor += 1
            }
            guard cursor < bytes.count, length > cursor - offset + 1,
                offset + length <= bytes.count,
                bytes[offset + length - 1] == 0x0A
            else {
                throw TarError.corrupt("a pax record is truncated.")
            }
            let record = bytes[(cursor + 1)..<(offset + length - 1)]
            if let equals = record.firstIndex(of: 0x3D) {
                let key = String(
                    decoding: record[..<equals], as: UTF8.self)
                let value = String(
                    decoding: record[(equals + 1)...], as: UTF8.self)
                switch key {
                case "path": path = value
                case "linkpath": linkPath = value
                case "size":
                    guard let parsed = UInt64(value) else {
                        throw TarError.corrupt(
                            "a pax size record is not a number.")
                    }
                    size = parsed
                default:
                    break
                }
            }
            offset += length
        }
        return (path, linkPath, size)
    }

    // MARK: CRC-32 (gzip trailer / header checks)

    private static let crc32Table: [UInt32] = (0..<256).map { index in
        var crc = UInt32(index)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? 0xEDB8_8320 ^ (crc >> 1) : crc >> 1
        }
        return crc
    }

    /// Running CRC-32 (IEEE, as in gzip). Start from `0xFFFF_FFFF` and
    /// XOR with `0xFFFF_FFFF` at the end. Pure.
    static func crc32Update(_ crc: UInt32, _ bytes: some Collection<UInt8>)
        -> UInt32
    {
        var crc = crc
        for byte in bytes {
            crc = crc32Table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc
    }

    static func crc32(_ data: Data) -> UInt32 {
        crc32Update(0xFFFF_FFFF, data) ^ 0xFFFF_FFFF
    }

    // MARK: Gzip header

    enum GzipHeaderParse: Equatable {
        case needMore
        case parsed(length: Int)
    }

    /// Parses a gzip member header (RFC 1952) at the start of `bytes`,
    /// including FLG/FEXTRA/FNAME/FCOMMENT/FHCRC. Returns `.needMore`
    /// when the buffer ends mid-header so the streaming reader can pull
    /// another chunk; throws on anything malformed. Pure.
    static func parseGzipHeader(
        _ bytes: [UInt8]
    ) throws -> GzipHeaderParse {
        if bytes.count >= 1, bytes[0] != 0x1F {
            throw TarError.corrupt("gzip magic is missing.")
        }
        if bytes.count >= 2, bytes[1] != 0x8B {
            throw TarError.corrupt("gzip magic is missing.")
        }
        guard bytes.count >= 10 else { return .needMore }
        guard bytes[2] == 8 else {
            throw TarError.unsupported(
                "gzip compression method \(bytes[2]) (only deflate).")
        }
        let flags = bytes[3]
        guard flags & 0xE0 == 0 else {
            throw TarError.corrupt("gzip header has reserved flag bits set.")
        }
        var offset = 10
        if flags & 0x04 != 0 {  // FEXTRA
            guard bytes.count >= offset + 2 else { return .needMore }
            let extraLength =
                Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
            offset += 2 + extraLength
            guard bytes.count >= offset else { return .needMore }
        }
        for flag: UInt8 in [0x08, 0x10] where flags & flag != 0 {
            // FNAME, then FCOMMENT: NUL-terminated strings.
            guard let end = bytes[offset...].firstIndex(of: 0) else {
                if bytes.count > 1 << 20 {
                    throw TarError.corrupt("a gzip header string is huge.")
                }
                return .needMore
            }
            offset = end + 1
        }
        if flags & 0x02 != 0 {  // FHCRC: low 16 bits of the header CRC.
            guard bytes.count >= offset + 2 else { return .needMore }
            let stored =
                UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
            let computed = crc32(Data(bytes[..<offset])) & 0xFFFF
            guard stored == computed else {
                throw TarError.corrupt("a gzip header CRC does not match.")
            }
            offset += 2
        }
        guard offset <= 1 << 20 else {
            throw TarError.corrupt("a gzip header is huge.")
        }
        return .parsed(length: offset)
    }

    // MARK: XZ index (decompressed-size estimate)

    /// Reads the uncompressed size of the *last* xz stream from its
    /// footer + index, without decompressing. Returns nil when the
    /// footer/index is not parseable from the tail of the file (the
    /// caller falls back to a heuristic estimate and a during-write
    /// free-space guard). Concatenated multi-stream files report only
    /// the last stream, so this is an estimate, never a promise. Pure
    /// given the file tail.
    static func xzIndexUncompressedSize(
        tail: Data, fileSize: UInt64
    ) -> UInt64? {
        let bytes = [UInt8](tail)
        guard fileSize >= 32, bytes.count >= 12 else { return nil }
        let footer = Array(bytes.suffix(12))
        guard footer[10] == 0x59, footer[11] == 0x5A else { return nil }
        let backwardSize =
            UInt64(footer[4]) | UInt64(footer[5]) << 8
            | UInt64(footer[6]) << 16 | UInt64(footer[7]) << 24
        let indexSize = (backwardSize + 1) * 4
        guard indexSize >= 8, fileSize >= 12 + indexSize else { return nil }
        let indexStart = fileSize - 12 - indexSize
        let tailStart = fileSize - UInt64(bytes.count)
        guard indexStart >= tailStart else { return nil }
        var cursor = Int(indexStart - tailStart)
        let indexEnd = cursor + Int(indexSize)
        guard cursor < bytes.count, bytes[cursor] == 0 else { return nil }
        cursor += 1
        func varint() -> UInt64? {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while cursor < indexEnd {
                let byte = bytes[cursor]
                cursor += 1
                value |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return value }
                shift += 7
                if shift > 63 { return nil }
            }
            return nil
        }
        guard let recordCount = varint(), recordCount <= 1_000_000
        else { return nil }
        var total: UInt64 = 0
        for _ in 0..<recordCount {
            guard varint() != nil,  // unpadded size
                let uncompressed = varint()
            else { return nil }
            let (sum, overflow) = total.addingReportingOverflow(uncompressed)
            guard !overflow else { return nil }
            total = sum
        }
        return total
    }

    /// `xzIndexUncompressedSize` over the tail of a real file.
    static func xzUncompressedSize(source: URL) -> UInt64? {
        guard let handle = try? FileHandle(forReadingFrom: source),
            let fileSize = try? handle.seekToEnd(), fileSize >= 32
        else { return nil }
        defer { try? handle.close() }
        let tailCount = min(fileSize, UInt64(16 << 20))
        guard (try? handle.seek(toOffset: fileSize - tailCount)) != nil,
            let tail = try? handle.read(upToCount: Int(tailCount))
        else { return nil }
        return xzIndexUncompressedSize(tail: tail, fileSize: fileSize)
    }

    // MARK: - Decompression to a file (wrapped disk images)

    /// Stream-decompresses `source` to `destination` (created/truncated
    /// by the caller), returning the bytes written. `progress` reports
    /// the fraction of compressed input consumed. `guard` is called
    /// with the running total before each chunk is written and may
    /// throw to abort (the free-space check); the caller removes the
    /// partial destination.
    static func decompressToFile(
        source: URL,
        format: Format,
        destination: URL,
        progress: @escaping @Sendable (Double, String) -> Void,
        guard guardChunk: (UInt64) throws -> Void
    ) throws -> UInt64 {
        let stream = try DecompressingTarSource(url: source, format: format)
        let out: FileHandle
        do {
            out = try FileHandle(forWritingTo: destination)
        } catch {
            throw TarError.corrupt(
                "cannot write the decompressed image: "
                    + error.localizedDescription)
        }
        defer { try? out.close() }
        var written: UInt64 = 0
        while true {
            let chunk = try stream.readUpTo(4 << 20)
            if chunk.isEmpty { break }
            try guardChunk(written + UInt64(chunk.count))
            do {
                try out.write(contentsOf: chunk)
            } catch {
                throw TarError.corrupt(
                    "cannot write the decompressed image: "
                        + error.localizedDescription)
            }
            written += UInt64(chunk.count)
            progress(stream.inputFraction, "Decompressing image…")
        }
        try out.synchronize()
        return written
    }
}

// MARK: - Tar entry reader

/// A pull source of decompressed tar bytes. `readExact` returns nil
/// only at a clean end of stream with zero bytes read; a partial read
/// is truncation and throws.
protocol TarByteSource: AnyObject {
    func readExact(_ count: Int) throws -> Data?
    func skip(_ count: UInt64) throws
    /// Consumes the rest of the stream, requiring every remaining byte
    /// to be zero (tar end blocks + padding) and the underlying
    /// compression stream to finish cleanly.
    func drainToEndRequiringZeros() throws
}

/// In-memory source, for unit tests of the pure parser.
final class DataTarSource: TarByteSource {
    private var data: Data
    private var offset = 0

    init(_ data: Data) {
        self.data = data
    }

    func readExact(_ count: Int) throws -> Data? {
        guard offset < data.count else { return nil }
        guard offset + count <= data.count else {
            throw TarRootfs.TarError.corrupt("the tar is truncated.")
        }
        defer { offset += count }
        return Data(data[offset..<(offset + count)])
    }

    func skip(_ count: UInt64) throws {
        guard UInt64(data.count - offset) >= count else {
            throw TarRootfs.TarError.corrupt("the tar is truncated.")
        }
        offset += Int(count)
    }

    func drainToEndRequiringZeros() throws {
        guard data[offset...].allSatisfy({ $0 == 0 }) else {
            throw TarRootfs.TarError.corrupt(
                "non-zero data follows the tar end blocks.")
        }
        offset = data.count
    }
}

/// Iterates tar entries over a `TarByteSource`, resolving ustar prefix,
/// pax `path`/`linkpath`/`size` overrides and GNU longname/longlink
/// (`L`/`K`) entries. The caller must consume each entry's data
/// (`skipEntryData`, `captureEntryData`, or a nested reader over
/// `entryDataSource()`) before asking for the next entry; unconsumed
/// data is skipped automatically.
final class TarArchiveReader {
    struct Entry {
        /// Resolved path as stored (not yet normalised/validated).
        var path: String
        var size: UInt64
        var typeFlag: UInt8
        var linkName: String

        var isRegular: Bool {
            typeFlag == 0 || typeFlag == 0x30 || typeFlag == 0x37  // \0 '0' '7'
        }
        var isDirectory: Bool { typeFlag == 0x35 }  // '5'
        var isHardlink: Bool { typeFlag == 0x31 }  // '1'
        var isSymlink: Bool { typeFlag == 0x32 }  // '2'
    }

    private let source: TarByteSource
    private var remaining: UInt64 = 0  // current entry data not consumed
    private var padding: UInt64 = 0  // 512-byte alignment after the data
    private var finished = false

    init(source: TarByteSource) {
        self.source = source
    }

    /// Next real entry, or nil at the end-of-archive blocks / clean
    /// EOF. Metadata entries (pax, GNU longname, volume labels, …) are
    /// folded into the entry they describe and never returned.
    func nextEntry() throws -> Entry? {
        try finishCurrent()
        if finished { return nil }
        var pendingPath: String?
        var pendingLink: String?
        var pendingSize: UInt64?
        while true {
            guard let block = try source.readExact(512) else {
                finished = true
                return nil
            }
            guard let header = try TarRootfs.parseHeader([UInt8](block))
            else {
                finished = true
                return nil
            }
            switch header.typeFlag {
            case 0x78:  // 'x' pax extended header for the next entry
                let data = try consumeRawData(
                    size: header.size, limit: 4 << 20, what: "pax header")
                let records = try TarRootfs.parsePaxRecords(data)
                pendingPath = records.path ?? pendingPath
                pendingLink = records.linkPath ?? pendingLink
                pendingSize = records.size ?? pendingSize
            case 0x4C:  // 'L' GNU longname
                pendingPath = try consumeRawString(
                    size: header.size, what: "GNU longname")
            case 0x4B:  // 'K' GNU longlink
                pendingLink = try consumeRawString(
                    size: header.size, what: "GNU longlink")
            case 0x67, 0x56, 0x44, 0x4E, 0x41, 0x45:
                // 'g' global pax, 'V' volume, 'D' dump dir, 'N' name
                // list, 'A'/'E' ACL/xattr sidecars: no entry follows
                // from these; skip their data.
                try consumeRawData(size: header.size, limit: nil, what: nil)
            case 0x53:  // 'S' GNU sparse: stored layout is not the file
                throw TarRootfs.TarError.unsupported(
                    "GNU sparse tar entries. Re-create the archive "
                        + "without --sparse.")
            default:
                let path =
                    pendingPath
                    ?? (header.prefix.isEmpty
                        ? header.name : header.prefix + "/" + header.name)
                let size = pendingSize ?? header.size
                remaining = size
                padding = (512 - size % 512) % 512
                return Entry(
                    path: path, size: size, typeFlag: header.typeFlag,
                    linkName: pendingLink ?? header.linkName)
            }
        }
    }

    /// Reads up to `count` bytes of the current entry's data.
    func readEntryData(max count: Int) throws -> Data {
        guard remaining > 0 else { return Data() }
        let wanted = Int(min(UInt64(count), remaining))
        guard let data = try source.readExact(wanted) else {
            throw TarRootfs.TarError.corrupt(
                "the tar ends inside an entry's data.")
        }
        remaining -= UInt64(data.count)
        return data
    }

    func skipEntryData() throws {
        if remaining > 0 {
            try source.skip(remaining)
            remaining = 0
        }
    }

    /// Captures the whole current entry, refusing entries over `limit`
    /// (manifest/config JSON is small; a huge one is not what it claims).
    func captureEntryData(limit: Int, what: String) throws -> Data {
        guard remaining <= UInt64(limit) else {
            throw TarRootfs.TarError.corrupt(
                "\(what) is implausibly large (\(remaining) bytes).")
        }
        var result = Data()
        while remaining > 0 {
            result.append(try readEntryData(max: 1 << 20))
        }
        return result
    }

    /// A byte source bounded to the current entry's data, for parsing a
    /// nested tar (a docker layer) in place without buffering it.
    func entryDataSource() -> TarByteSource {
        LimitedTarSource(reader: self)
    }

    /// After `nextEntry()` returns nil: verifies the rest of the stream
    /// is tar padding and the compression finished cleanly.
    func drainSource() throws {
        try finishCurrent()
        try source.drainToEndRequiringZeros()
    }

    fileprivate var entryRemaining: UInt64 { remaining }

    private func finishCurrent() throws {
        try skipEntryData()
        if padding > 0 {
            try source.skip(padding)
            padding = 0
        }
    }

    private func consumeRawData(
        size: UInt64, limit: Int?, what: String?
    ) throws -> Data {
        remaining = size
        padding = (512 - size % 512) % 512
        let data: Data
        if let limit, let what {
            data = try captureEntryData(limit: limit, what: what)
        } else {
            try skipEntryData()
            data = Data()
        }
        try finishCurrent()
        return data
    }

    private func consumeRawString(size: UInt64, what: String) throws -> String {
        let data = try consumeRawData(size: size, limit: 1 << 20, what: what)
        let bytes = [UInt8](data).prefix { $0 != 0 }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Bounds a nested reader to one entry of the outer archive.
private final class LimitedTarSource: TarByteSource {
    private let reader: TarArchiveReader

    init(reader: TarArchiveReader) {
        self.reader = reader
    }

    func readExact(_ count: Int) throws -> Data? {
        guard reader.entryRemaining > 0 else { return nil }
        guard UInt64(count) <= reader.entryRemaining else {
            throw TarRootfs.TarError.corrupt(
                "a nested tar overruns its containing entry.")
        }
        let data = try reader.readEntryData(max: count)
        guard data.count == count else {
            throw TarRootfs.TarError.corrupt("a nested tar is truncated.")
        }
        return data
    }

    func skip(_ count: UInt64) throws {
        guard count <= reader.entryRemaining else {
            throw TarRootfs.TarError.corrupt(
                "a nested tar overruns its containing entry.")
        }
        var left = count
        while left > 0 {
            let chunk = try reader.readEntryData(
                max: Int(min(left, UInt64(1 << 20))))
            if chunk.isEmpty {
                throw TarRootfs.TarError.corrupt(
                    "a nested tar is truncated.")
            }
            left -= UInt64(chunk.count)
        }
    }

    func drainToEndRequiringZeros() throws {
        while reader.entryRemaining > 0 {
            let chunk = try reader.readEntryData(max: 1 << 20)
            guard chunk.allSatisfy({ $0 == 0 }) else {
                throw TarRootfs.TarError.corrupt(
                    "non-zero data follows a nested tar's end blocks.")
            }
        }
    }
}

// MARK: - Streaming decompression

/// Decompresses a tar file on demand via Apple Compression:
/// `COMPRESSION_LZMA` decodes the xz container, and gzip is handled by
/// stripping each member's header/trailer and feeding the raw deflate
/// body to `COMPRESSION_ZLIB` (which is raw DEFLATE, as the qcow2
/// cluster decoder in ImageConverter already relies on). Multi-member
/// gzip and concatenated xz streams are followed; gzip CRC-32 and
/// length are verified per member, so a truncated or damaged archive
/// fails validation instead of reaching the guest.
final class DecompressingTarSource: TarByteSource {
    private let handle: FileHandle
    private let format: TarRootfs.Format
    private let fileSize: UInt64

    private var buffer = Data()
    private var bufferOffset = 0
    private var outputEOF = false

    /// Compressed bytes read from the file but not yet consumed by the
    /// decoder stage (gzip header/trailer parsing and the compression
    /// stream share this queue).
    private var pendingInput = Data()
    private var fileEOF = false
    private var inputRead: UInt64 = 0

    private enum Stage {
        case gzipHeader
        case body
        case gzipTrailer
        case xzPadding
        case done
    }
    private var stage: Stage
    private var stream: compression_stream?
    private var memberCRC: UInt32 = 0xFFFF_FFFF
    private var memberOutput: UInt64 = 0
    private var sawMember = false

    init(url: URL, format: TarRootfs.Format) throws {
        do {
            handle = try FileHandle(forReadingFrom: url)
            fileSize = try handle.seekToEnd()
            try handle.seek(toOffset: 0)
        } catch {
            throw TarRootfs.TarError.corrupt(
                "cannot read the archive: \(error.localizedDescription)")
        }
        self.format = format
        switch format {
        case .plain: stage = .done  // no decoder stage; reads pass through
        case .gzip: stage = .gzipHeader
        case .xz: stage = .body
        }
    }

    deinit {
        destroyStream()
        try? handle.close()
    }

    /// Fraction of compressed input consumed, for progress reporting.
    var inputFraction: Double {
        guard fileSize > 0 else { return 1 }
        let consumed = inputRead - UInt64(pendingInput.count)
        return min(1, Double(consumed) / Double(fileSize))
    }

    // MARK: TarByteSource

    func readExact(_ count: Int) throws -> Data? {
        while buffer.count - bufferOffset < count {
            if try !fillBuffer() { break }
        }
        let available = buffer.count - bufferOffset
        if available == 0 { return nil }
        guard available >= count else {
            throw TarRootfs.TarError.corrupt("the archive is truncated.")
        }
        defer { advanceBuffer(by: count) }
        return Data(buffer[bufferOffset..<(bufferOffset + count)])
    }

    /// Up to `count` decompressed bytes; empty only at clean EOF.
    func readUpTo(_ count: Int) throws -> Data {
        if buffer.count - bufferOffset == 0 {
            _ = try fillBuffer()
        }
        let available = min(count, buffer.count - bufferOffset)
        guard available > 0 else { return Data() }
        defer { advanceBuffer(by: available) }
        return Data(buffer[bufferOffset..<(bufferOffset + available)])
    }

    func skip(_ count: UInt64) throws {
        var left = count
        while left > 0 {
            let available = buffer.count - bufferOffset
            if available > 0 {
                let step = min(UInt64(available), left)
                advanceBuffer(by: Int(step))
                left -= step
            } else if try !fillBuffer() {
                throw TarRootfs.TarError.corrupt(
                    "the archive is truncated.")
            }
        }
    }

    func drainToEndRequiringZeros() throws {
        while true {
            let chunk = try readUpTo(1 << 20)
            if chunk.isEmpty { return }
            guard chunk.allSatisfy({ $0 == 0 }) else {
                throw TarRootfs.TarError.corrupt(
                    "non-zero data follows the tar end blocks.")
            }
        }
    }

    // MARK: Buffer plumbing

    private func advanceBuffer(by count: Int) {
        bufferOffset += count
        if bufferOffset >= 1 << 20 {
            buffer = Data(buffer.dropFirst(bufferOffset))
            bufferOffset = 0
        }
    }

    /// Appends one decompressed chunk to the buffer. False at clean EOF.
    private func fillBuffer() throws -> Bool {
        if outputEOF { return false }
        guard let chunk = try produceChunk() else {
            outputEOF = true
            return false
        }
        buffer.append(chunk)
        return true
    }

    private func readMoreInput() throws -> Bool {
        if fileEOF { return false }
        let chunk: Data?
        do {
            chunk = try handle.read(upToCount: 256 << 10)
        } catch {
            throw TarRootfs.TarError.corrupt(
                "cannot read the archive: \(error.localizedDescription)")
        }
        guard let chunk, !chunk.isEmpty else {
            fileEOF = true
            return false
        }
        pendingInput.append(chunk)
        inputRead += UInt64(chunk.count)
        return true
    }

    private func consumePending(_ count: Int) {
        pendingInput = Data(pendingInput.dropFirst(count))
    }

    // MARK: Decoder state machine

    /// One chunk of decompressed output, or nil at clean end of stream.
    /// Throws on truncation/corruption, including a gzip member whose
    /// trailer does not match its body.
    private func produceChunk() throws -> Data? {
        if format == .plain {
            do {
                guard let chunk = try handle.read(upToCount: 256 << 10),
                    !chunk.isEmpty
                else {
                    inputRead = fileSize
                    return nil
                }
                inputRead += UInt64(chunk.count)
                return chunk
            } catch let error as TarRootfs.TarError {
                throw error
            } catch {
                throw TarRootfs.TarError.corrupt(
                    "cannot read the archive: \(error.localizedDescription)")
            }
        }
        while true {
            switch stage {
            case .done:
                return nil
            case .gzipHeader:
                if pendingInput.isEmpty {
                    if try readMoreInput() { continue }
                    // Clean EOF between members (or, with no member at
                    // all, an empty file detect() should not have let
                    // through).
                    guard sawMember else {
                        throw TarRootfs.TarError.corrupt(
                            "the gzip file is empty.")
                    }
                    stage = .done
                    return nil
                }
                switch try TarRootfs.parseGzipHeader([UInt8](pendingInput)) {
                case .needMore:
                    if try readMoreInput() { continue }
                    throw TarRootfs.TarError.corrupt(
                        "a gzip header is truncated.")
                case .parsed(let length):
                    consumePending(length)
                    memberCRC = 0xFFFF_FFFF
                    memberOutput = 0
                    sawMember = true
                    try startStream(algorithm: COMPRESSION_ZLIB)
                    stage = .body
                }
            case .body:
                if stream == nil {
                    // First xz stream (gzip starts its stream in the
                    // header stage; later xz streams in xzPadding).
                    try startStream(algorithm: COMPRESSION_LZMA)
                    sawMember = true
                }
                if pendingInput.isEmpty {
                    if try readMoreInput() { continue }
                    throw TarRootfs.TarError.corrupt(
                        "the compressed stream is truncated.")
                }
                let (chunk, ended) = try runStream()
                if ended {
                    destroyStream()
                    stage = format == .gzip ? .gzipTrailer : .xzPadding
                }
                if !chunk.isEmpty {
                    if format == .gzip {
                        memberCRC = TarRootfs.crc32Update(memberCRC, chunk)
                        memberOutput += UInt64(chunk.count)
                    }
                    return chunk
                }
                // No output this round: either the stream ended (loop
                // into the trailer/padding stage) or it needs more
                // input (loop reads more, or throws at EOF above).
                continue
            case .gzipTrailer:
                while pendingInput.count < 8 {
                    if try !readMoreInput() {
                        throw TarRootfs.TarError.corrupt(
                            "a gzip trailer is truncated.")
                    }
                }
                let trailer = [UInt8](pendingInput.prefix(8))
                let expectedCRC =
                    UInt32(trailer[0]) | UInt32(trailer[1]) << 8
                    | UInt32(trailer[2]) << 16 | UInt32(trailer[3]) << 24
                let expectedSize =
                    UInt32(trailer[4]) | UInt32(trailer[5]) << 8
                    | UInt32(trailer[6]) << 16 | UInt32(trailer[7]) << 24
                guard memberCRC ^ 0xFFFF_FFFF == expectedCRC,
                    UInt32(memberOutput & 0xFFFF_FFFF) == expectedSize
                else {
                    throw TarRootfs.TarError.corrupt(
                        "a gzip member's CRC/length does not match its "
                            + "contents.")
                }
                consumePending(8)
                stage = .gzipHeader  // a further member may follow
            case .xzPadding:
                // Stream padding is zero bytes to a 4-byte boundary,
                // then either EOF or another xz stream.
                let zeros = pendingInput.prefix { $0 == 0 }.count
                if zeros > 0 {
                    consumePending(zeros)
                    continue
                }
                if pendingInput.isEmpty {
                    if try readMoreInput() { continue }
                    stage = .done
                    return nil
                }
                // Non-zero leftover must be a concatenated xz stream;
                // the decoder validates its magic and checks.
                try startStream(algorithm: COMPRESSION_LZMA)
                stage = .body
            }
        }
    }

    private func startStream(algorithm: compression_algorithm) throws {
        var newStream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: -1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: -1)!,
            src_size: 0,
            state: nil)
        let status = compression_stream_init(
            &newStream, COMPRESSION_STREAM_DECODE, algorithm)
        guard status == COMPRESSION_STATUS_OK else {
            throw TarRootfs.TarError.corrupt(
                "cannot start the decompressor.")
        }
        stream = newStream
    }

    private func destroyStream() {
        if var active = stream {
            compression_stream_destroy(&active)
            stream = nil
        }
    }

    /// Feeds the pending input to the decoder once. Returns the output
    /// chunk and whether the compressed stream ended; unconsumed input
    /// (gzip trailer / xz padding / next member) stays in pendingInput.
    ///
    /// COMPRESSION_STREAM_FINALIZE is deliberately never passed: the
    /// deflate/xz stream is self-terminating, and the bytes after it
    /// belong to the trailer/next member, not to this stream. Running
    /// out of file before the stream ends is reported as truncation by
    /// the caller.
    private func runStream() throws -> (chunk: Data, ended: Bool) {
        guard var active = stream else {
            throw TarRootfs.TarError.corrupt("the decompressor is not running.")
        }
        var destination = [UInt8](repeating: 0, count: 256 << 10)
        let input = [UInt8](pendingInput)
        var status: compression_status = COMPRESSION_STATUS_OK
        destination.withUnsafeMutableBufferPointer { dst in
            input.withUnsafeBufferPointer { src in
                // destination is a fixed non-empty buffer, so its base
                // address is never nil; dst_ptr is non-optional.
                active.dst_ptr = dst.baseAddress!
                active.dst_size = dst.count
                // src_ptr is non-optional; empty input points at dst
                // with src_size 0, so nothing is read from it.
                active.src_ptr = src.baseAddress ?? UnsafePointer(dst.baseAddress!)
                active.src_size = src.count
                status = compression_stream_process(&active, 0)
            }
        }
        stream = active
        let consumed = input.count - active.src_size
        let produced = destination.count - active.dst_size
        if consumed > 0 {
            consumePending(consumed)
        }
        switch status {
        case COMPRESSION_STATUS_OK:
            if produced == 0, consumed == 0 {
                // Decoder wants more input than the pending chunk held
                // (a partial block); pull the next file chunk. If the
                // file is exhausted the stream can never finish.
                if try !readMoreInput() {
                    throw TarRootfs.TarError.corrupt(
                        "the compressed stream is truncated.")
                }
            }
            return (Data(destination.prefix(produced)), false)
        case COMPRESSION_STATUS_END:
            return (Data(destination.prefix(produced)), true)
        default:
            throw TarRootfs.TarError.corrupt(
                format == .xz
                    ? "the xz stream does not decode."
                    : "the gzip deflate stream does not decode.")
        }
    }
}
