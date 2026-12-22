// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import Kernarium

/// Tar, gzip-header, Docker-archive and xz-index parsing for archive
/// guests. Destination: KernariumTests/TarRootfsTests.swift.
///
/// Reconciled against the real piece-A implementation in
/// `TarRootfs.swift` (the earlier draft was written against an assumed
/// API). The surface under test is:
///
///     enum TarRootfs {
///         enum Format: Equatable { case plain, gzip, xz }  // + names
///         enum Kind: Equatable { case rootfs, docker }
///         struct Info { kind, format, entryCount, unpackedBytes,
///                       stagingBytes, layerCount, whiteoutCount,
///                       initPath }
///         enum TarError: LocalizedError {  // NOT Equatable
///             case corrupt(String), unsupported(String)
///             case unsafePath(String), noInit(String)
///         }
///         static func detect(source: URL) -> Format?
///         static func isTarHeader(_ data: Data) -> Bool
///         static func validate(source: URL, format: Format,
///             progress: @escaping @Sendable (Double, String) -> Void)
///             throws -> Info
///         struct DockerManifest { configPath, layerPaths }
///         static func parseDockerManifest(_ data: Data) throws
///             -> DockerManifest?   // nil = not docker-shaped
///         static func normalizedPath(_ raw: String) throws -> String?
///             // nil = the root entry itself
///         enum Whiteout: Equatable {
///             case delete(target: String)
///             case opaque(directory: String)
///         }
///         static func whiteout(forNormalizedPath path: String)
///             -> Whiteout?         // nil = not a whiteout
///         struct Header { name, size, typeFlag, linkName, prefix }
///         static func parseHeader(_ block: [UInt8]) throws -> Header?
///         static func headerNumber(_ block: [UInt8],
///             _ range: Range<Int>, field: String) throws -> UInt64
///         static func parsePaxRecords(_ data: Data) throws
///             -> (path: String?, linkPath: String?, size: UInt64?)
///         static func crc32Update(_ crc: UInt32,
///             _ bytes: some Collection<UInt8>) -> UInt32
///         static func crc32(_ data: Data) -> UInt32
///         enum GzipHeaderParse: Equatable {
///             case needMore, parsed(length: Int)
///         }
///         static func parseGzipHeader(_ bytes: [UInt8]) throws
///             -> GzipHeaderParse
///         static func xzIndexUncompressedSize(tail: Data,
///             fileSize: UInt64) -> UInt64?
///     }
///     final class TarArchiveReader {
///         struct Entry { path, size, typeFlag, linkName: String,
///                        isRegular, isDirectory, isHardlink, isSymlink }
///         init(source: TarByteSource)
///         func nextEntry() throws -> Entry?
///         func skipEntryData() throws
///         func drainSource() throws
///     }
///     final class DataTarSource: TarByteSource { init(_ data: Data) }
///
/// Semantics that differ from the assumed API and are pinned here:
/// - There is no `entries(in:)`: entries come from `TarArchiveReader`
///   over `DataTarSource`, with paths and link names exactly as stored
///   (not normalised, `linkName` is "" rather than nil, a NUL type flag
///   stays 0). Normalisation and traversal rejection live in
///   `normalizedPath` / `validate`, so they are tested there.
/// - Trailing non-zero data after the end blocks is corruption
///   (`drainSource` throws), not ignored padding. An empty archive is a
///   clean EOF for the reader; `validate` rejects it as `noInit`.
/// - `parseGzipHeader` is a streaming header parser: a buffer that ends
///   mid-header is `.needMore`, not an error, and it knows nothing
///   about the 8-byte trailer (that is the streaming source's job).
///   FHCRC is verified, so fixtures carry real header CRCs.
/// - Docker: exactly one image; `parseDockerManifest` returns nil for
///   JSON that is not docker-shaped instead of throwing, and there is
///   no `repoTags` / `layersToApply` — `layerPaths` is already in
///   application (base-first) order.
/// - Free-space estimation is not in TarRootfs at all: it is private to
///   ImageConverter (`ensureFreeSpace`, saturating helpers), so the
///   assumed `estimatedRequiredBytes` / `hasSufficientFreeSpace` tests
///   are dropped rather than adapted.
struct TarRootfsTests {
    // MARK: - Tar entry reader

    @Test
    func ustarEntriesCarryRawPathSizeTypeAndLink() throws {
        var tar = Data()
        tar += Self.entry(name: "./etc/", type: UInt8(ascii: "5"))
        tar += Self.entry(name: "./etc/passwd", payload: Data("root::\n".utf8))
        tar += Self.entry(
            name: "bin/sh", type: UInt8(ascii: "2"), link: "/bin/busybox"
        )
        tar += Self.entry(
            name: "bin/ash", type: UInt8(ascii: "1"), link: "./bin/sh"
        )
        tar += Data(count: 1024)

        let entries = try Self.collectEntries(tar)
        // The reader resolves metadata but does not normalise: "./"
        // prefixes and link targets arrive exactly as stored.
        #expect(
            entries.map(\.path)
                == ["./etc/", "./etc/passwd", "bin/sh", "bin/ash"]
        )
        #expect(entries[0].isDirectory)
        #expect(entries[1].size == 7)
        #expect(entries[1].typeFlag == UInt8(ascii: "0"))
        #expect(entries[1].isRegular)
        #expect(entries[1].linkName == "")
        // A symlink target is guest content, not a path to unpack into.
        #expect(entries[2].isSymlink)
        #expect(entries[2].linkName == "/bin/busybox")
        // A hardlink target is also verbatim here; validate() is what
        // traversal-checks it (see traversalIsRejectedByValidate).
        #expect(entries[3].isHardlink)
        #expect(entries[3].linkName == "./bin/sh")
    }

    @Test
    func nulTypeFlagIsARegularFile() throws {
        var tar = Self.entry(
            name: "etc/hostname", payload: Data("guest\n".utf8), type: 0
        )
        tar += Data(count: 1024)
        let entries = try Self.collectEntries(tar)
        #expect(entries.first?.typeFlag == 0)
        #expect(entries.first?.isRegular == true)
    }

    @Test
    func ustarPrefixJoinsTheName() throws {
        let prefix = String(repeating: "a", count: 60)
        var tar = Self.entry(name: "etc/passwd", prefix: prefix)
        tar += Data(count: 1024)
        let entries = try Self.collectEntries(tar)
        #expect(entries.first?.path == "\(prefix)/etc/passwd")
    }

    @Test
    func paxPathLinkpathAndSizeOverrideTheHeader() throws {
        let longPath = "usr/lib/" + String(repeating: "deep/", count: 30) + "lib.so"
        var pax = Data()
        pax += Self.paxRecord(key: "path", value: longPath)
        pax += Self.paxRecord(key: "linkpath", value: "lib.so.1")
        pax += Self.paxRecord(key: "size", value: "3")
        pax += Self.paxRecord(key: "SCHILY.xattr.user.selinux", value: "ignored")
        var tar = Self.entry(
            name: "PaxHeaders/lib.so", payload: pax, type: UInt8(ascii: "x")
        )
        // Header size is deliberately wrong; the pax size governs the
        // walk, so the payload here is exactly the 3 bytes pax declares.
        tar += Self.entry(
            name: "truncated-name", payload: Data("abc".utf8),
            type: UInt8(ascii: "2"), declaredSize: 999
        )
        tar += Data(count: 1024)

        let entries = try Self.collectEntries(tar)
        #expect(entries.count == 1)
        #expect(entries.first?.path == longPath)
        #expect(entries.first?.linkName == "lib.so.1")
        #expect(entries.first?.size == 3)
    }

    @Test
    func paxRecordsParseDirectly() throws {
        var pax = Data()
        pax += Self.paxRecord(key: "path", value: "a/b")
        pax += Self.paxRecord(key: "size", value: "42")
        pax += Self.paxRecord(key: "comment", value: "ignored")
        let records = try TarRootfs.parsePaxRecords(pax)
        #expect(records.path == "a/b")
        #expect(records.linkPath == nil)
        #expect(records.size == 42)

        #expect(Self.throwsCorrupt {
            _ = try TarRootfs.parsePaxRecords(
                Self.paxRecord(key: "size", value: "not-a-number")
            )
        })
        // Declared record length runs past the end of the data.
        #expect(Self.throwsCorrupt {
            _ = try TarRootfs.parsePaxRecords(Data("99 path=a/b\n".utf8))
        })
    }

    @Test
    func gnuLongnameAndLonglinkApplyToTheNextEntry() throws {
        let longName = String(repeating: "verylong/", count: 20) + "file"
        var tar = Self.entry(
            name: "././@LongLink", payload: Data((longName + "\0").utf8),
            type: UInt8(ascii: "L")
        )
        tar += Self.entry(
            name: "././@LongLink", payload: Data("target/path\0".utf8),
            type: UInt8(ascii: "K")
        )
        tar += Self.entry(name: "short", type: UInt8(ascii: "1"))
        tar += Data(count: 1024)

        let entries = try Self.collectEntries(tar)
        #expect(entries.count == 1)
        #expect(entries.first?.path == longName)
        #expect(entries.first?.linkName == "target/path")
    }

    @Test
    func globalPaxIsSkippedAndSparseIsUnsupported() throws {
        var tar = Self.entry(
            name: "pax_global_header",
            payload: Self.paxRecord(key: "comment", value: "hi"),
            type: UInt8(ascii: "g")
        )
        tar += Self.entry(name: "etc/hostname", payload: Data("guest\n".utf8))
        tar += Data(count: 1024)
        #expect(try Self.collectEntries(tar).map(\.path) == ["etc/hostname"])

        var sparse = Self.entry(name: "sparse-file", type: UInt8(ascii: "S"))
        sparse += Data(count: 1024)
        #expect(Self.throwsUnsupported {
            _ = try Self.collectEntries(sparse)
        })
    }

    @Test
    func zeroBlocksEndTheArchiveAndDrainRejectsTrailingData() throws {
        var tar = Self.entry(name: "etc/hostname", payload: Data("guest\n".utf8))
        tar += Data(count: 1024)
        // Reader alone stops at the end blocks…
        #expect(try Self.collectEntries(tar).map(\.path) == ["etc/hostname"])
        // …and draining an all-zero tail is clean.
        #expect(try Self.collectAndDrain(tar).map(\.path) == ["etc/hostname"])
        #expect(try Self.collectAndDrain(Data(count: 1024)).isEmpty)

        // Non-zero data after the end blocks is corruption, not padding
        // to ignore: a truncated-then-appended archive must not pass.
        var trailing = tar
        trailing += Self.entry(name: "etc/never-seen")
        #expect(Self.throwsCorrupt {
            _ = try Self.collectAndDrain(trailing)
        })
    }

    @Test
    func truncatedAndCorruptArchivesThrow() throws {
        // Empty input is a clean EOF for the reader (validate() is what
        // rejects it, as noInit — see validateRejectsArchivesWithoutInit).
        #expect(try Self.collectEntries(Data()).isEmpty)
        // A partial header block is truncation.
        #expect(Self.throwsCorrupt {
            _ = try Self.collectEntries(Data(count: 100))
        })
        // Header promises 600 payload bytes; only one block follows.
        // The shortfall surfaces when the reader skips the entry data
        // on the way to the next header.
        let short = Self.entry(
            name: "big", payload: Data(count: 512), declaredSize: 600
        )
        #expect(Self.throwsCorrupt {
            _ = try Self.collectEntries(short)
        })
        var corrupt = Self.entry(name: "etc/passwd")
        corrupt[10] ^= 0xFF  // inside the name, checksum now wrong
        corrupt += Data(count: 1024)
        #expect(Self.throwsCorrupt {
            _ = try Self.collectEntries(corrupt)
        })
    }

    // MARK: - Header parsing

    @Test
    func parseHeaderReadsFieldsAndEndBlock() throws {
        let block = [UInt8](
            Self.entry(
                name: "etc/passwd", payload: Data("root::\n".utf8),
                type: UInt8(ascii: "2"), link: "/etc/shadow",
                prefix: "usr"
            ).prefix(512)
        )
        let header = try TarRootfs.parseHeader(block)
        #expect(header?.name == "etc/passwd")
        #expect(header?.size == 7)
        #expect(header?.typeFlag == UInt8(ascii: "2"))
        #expect(header?.linkName == "/etc/shadow")
        #expect(header?.prefix == "usr")

        let end = try TarRootfs.parseHeader([UInt8](repeating: 0, count: 512))
        #expect(end == nil)
        #expect(Self.throwsCorrupt {
            _ = try TarRootfs.parseHeader([UInt8](repeating: 0, count: 100))
        })
    }

    @Test
    func isTarHeaderRequiresUstarMagicAndChecksum() throws {
        let tar = Self.entry(name: "etc/passwd")
        #expect(TarRootfs.isTarHeader(tar))
        #expect(!TarRootfs.isTarHeader(Data(count: 512)))
        #expect(!TarRootfs.isTarHeader(Data(count: 100)))

        // A v7 header (no ustar magic, valid checksum) still parses —
        // docker layers may carry them — but plain-tar detection is
        // stricter, so it is not recognised as a tar file.
        var v7 = [UInt8](tar.prefix(512))
        for index in 257..<265 { v7[index] = 0 }
        let v7Data = Self.withFixedChecksum(Data(v7))
        #expect(!TarRootfs.isTarHeader(v7Data))
        let header = try TarRootfs.parseHeader([UInt8](v7Data))
        #expect(header?.name == "etc/passwd")

        // Right magic, wrong checksum: not a tar header.
        var corrupt = tar
        corrupt[10] ^= 0xFF
        #expect(!TarRootfs.isTarHeader(corrupt))
    }

    @Test
    func numericFieldsReadOctalAndBase256() throws {
        #expect(try Self.headerNumber(Array("00000000017\0".utf8)) == 15)
        #expect(try Self.headerNumber(Array("  644 \0".utf8)) == 0o644)
        #expect(try Self.headerNumber([0, 0, 0]) == 0)
        #expect(try Self.headerNumber([]) == 0)
        // Base-256: high bit set, big-endian magnitude, marker bit and
        // the 0x40 sign bit excluded from the value.
        var field = [UInt8](repeating: 0, count: 12)
        field[0] = 0x80
        field[7] = 0x01  // 2^32
        field[11] = 0x05
        #expect(try Self.headerNumber(field) == 4_294_967_301)
        #expect(Self.throwsCorrupt {
            _ = try Self.headerNumber(Array("12x4\0".utf8))
        })
        #expect(Self.throwsCorrupt {
            _ = try Self.headerNumber(Array("128\0".utf8))  // not octal
        })
        // A negative base-256 value has no meaning for a size or mode.
        #expect(Self.throwsCorrupt {
            _ = try Self.headerNumber([UInt8](repeating: 0xFF, count: 12))
        })
        // A base-256 value too wide for UInt64 overflows.
        var overflowing = [UInt8](repeating: 0xFF, count: 12)
        overflowing[0] = 0xBF  // marker set, sign clear, high bits set
        #expect(Self.throwsCorrupt {
            _ = try Self.headerNumber(overflowing)
        })
    }

    // MARK: - Path safety

    @Test
    func normalizedPathStripsDotComponentsAndRejectsTraversal() throws {
        #expect(try TarRootfs.normalizedPath("./etc/passwd") == "etc/passwd")
        #expect(try TarRootfs.normalizedPath("etc/") == "etc")
        #expect(try TarRootfs.normalizedPath("etc//passwd") == "etc/passwd")
        #expect(try TarRootfs.normalizedPath("etc/./passwd") == "etc/passwd")
        // The root entry itself normalises to nil, not ".".
        #expect(try TarRootfs.normalizedPath("./") == nil)
        #expect(try TarRootfs.normalizedPath(".") == nil)
        #expect(try TarRootfs.normalizedPath("") == nil)
        for unsafe in [
            "/", "/etc/passwd", "../etc/passwd", "etc/../../etc/passwd",
            "etc/../passwd", "..", "a/..", "etc/\0passwd",
        ] {
            #expect(
                Self.throwsUnsafePath {
                    _ = try TarRootfs.normalizedPath(unsafe)
                },
                "\(unsafe)"
            )
        }
    }

    // MARK: - Gzip header parsing

    @Test
    func gzipHeaderSkipsEveryVariant() throws {
        let deflate: [UInt8] = [0x4B, 0x4C, 0x1C, 0x05, 0x00]
        let trailer = [UInt8](repeating: 0, count: 8)
        // FLG bits: FTEXT 1, FHCRC 2, FEXTRA 4, FNAME 8, FCOMMENT 16.
        // FHCRC values are the real low 16 bits of the header CRC-32;
        // the parser verifies them.
        let variants: [(flags: UInt8, extra: [UInt8])] = [
            (0, []),
            (1, []),
            (4, [3, 0, 0x41, 0x42, 0x43]),  // XLEN=3, little-endian
            (8, Array("rootfs.tar\0".utf8)),
            (16, Array("built by hand\0".utf8)),
            (2, [0xA7, 0x77]),  // header CRC16 for this exact header
            (
                4 | 8 | 16 | 2,
                [2, 0, 0x41, 0x42] + Array("name\0".utf8)
                    + Array("comment\0".utf8) + [0xE6, 0xB6]
            ),
        ]
        for (flags, extra) in variants {
            var gzip: [UInt8] = [0x1F, 0x8B, 8, flags, 0, 0, 0, 0, 0, 3]
            gzip += extra + deflate + trailer
            let result = try TarRootfs.parseGzipHeader(gzip)
            #expect(result == .parsed(length: 10 + extra.count), "flags \(flags)")
            // The parsed length lands exactly on the deflate body; the
            // trailer is the streaming source's concern, not this
            // parser's.
            #expect(
                Array(gzip[(10 + extra.count)...].prefix(deflate.count))
                    == deflate,
                "flags \(flags)"
            )
        }
        // A bare header with nothing after it still parses; running out
        // of file is reported by the streaming source, not here.
        let bare = try TarRootfs.parseGzipHeader(
            [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3]
        )
        #expect(bare == .parsed(length: 10))
    }

    @Test
    func gzipHeaderNeedsMoreVersusRejects() throws {
        // Buffers that simply end mid-header ask for more input.
        let needMore: [[UInt8]] = [
            [],
            [0x1F],
            [0x1F, 0x8B],  // truncated fixed header
            // FEXTRA promises 16 bytes, 2 follow.
            [0x1F, 0x8B, 8, 4, 0, 0, 0, 0, 0, 3, 16, 0, 0x41, 0x42],
            // FNAME never NUL-terminated within the buffer. (With a
            // trailer appended, its zero bytes would terminate the
            // scan — the streaming parser cannot tell the difference,
            // which is why this fixture omits it.)
            [0x1F, 0x8B, 8, 8, 0, 0, 0, 0, 0, 3] + Array("name".utf8),
        ]
        for bytes in needMore {
            let result = try TarRootfs.parseGzipHeader(bytes)
            #expect(result == .needMore, "\(bytes)")
        }

        let corrupt: [[UInt8]] = [
            [0x1E, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3],  // magic
            [0x1F, 0x00, 8, 0, 0, 0, 0, 0, 0, 3],  // magic, second byte
            [0x1F, 0x8B, 8, 0x20, 0, 0, 0, 0, 0, 3],  // reserved flag
            // FHCRC present but wrong for this header.
            [0x1F, 0x8B, 8, 2, 0, 0, 0, 0, 0, 3, 0x34, 0x12],
        ]
        for bytes in corrupt {
            #expect(
                Self.throwsCorrupt {
                    _ = try TarRootfs.parseGzipHeader(bytes)
                },
                "\(bytes)"
            )
        }
        // A compression method other than deflate is unsupported,
        // not corrupt.
        #expect(Self.throwsUnsupported {
            _ = try TarRootfs.parseGzipHeader(
                [0x1F, 0x8B, 7, 0, 0, 0, 0, 0, 0, 3]
            )
        })
    }

    @Test
    func crc32MatchesTheStandardCheckValue() {
        #expect(TarRootfs.crc32(Data("123456789".utf8)) == 0xCBF4_3926)
        #expect(TarRootfs.crc32(Data()) == 0)
        // crc32Update chains: split input, same result.
        var crc: UInt32 = 0xFFFF_FFFF
        crc = TarRootfs.crc32Update(crc, Array("1234".utf8))
        crc = TarRootfs.crc32Update(crc, Array("56789".utf8))
        #expect(crc ^ 0xFFFF_FFFF == 0xCBF4_3926)
    }

    // MARK: - XZ index

    @Test
    func xzIndexReadsUncompressedSize() {
        // One record: index (8 bytes) + footer (12 bytes) as the file
        // tail. Backward size 1 => index size (1 + 1) * 4 = 8.
        let index: [UInt8] = [0x00, 0x01, 0x64, 0xE8, 0x07, 0, 0, 0]
        //          unpadded=100 ──┘    └── uncompressed=1000 (varint)
        let footer: [UInt8] = [0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0x59, 0x5A]
        #expect(
            TarRootfs.xzIndexUncompressedSize(
                tail: Data(index + footer), fileSize: 100
            ) == 1000
        )

        // Two records sum: 32 + 48 = 80. Backward size 2 => 12-byte index.
        let index2: [UInt8] = [
            0x00, 0x02, 0x10, 0x20, 0x10, 0x30, 0, 0, 0, 0, 0, 0,
        ]
        let footer2: [UInt8] = [0, 0, 0, 0, 2, 0, 0, 0, 0, 1, 0x59, 0x5A]
        #expect(
            TarRootfs.xzIndexUncompressedSize(
                tail: Data(index2 + footer2), fileSize: 64
            ) == 80
        )

        // Unparseable tails are nil (caller falls back to a heuristic),
        // never a guess: bad footer magic, too-small file, and a
        // non-zero index indicator.
        var badFooter = footer
        badFooter[10] = 0x00
        #expect(
            TarRootfs.xzIndexUncompressedSize(
                tail: Data(index + badFooter), fileSize: 100
            ) == nil
        )
        #expect(
            TarRootfs.xzIndexUncompressedSize(
                tail: Data(index + footer), fileSize: 20
            ) == nil
        )
        var badIndex = index
        badIndex[0] = 0x01
        #expect(
            TarRootfs.xzIndexUncompressedSize(
                tail: Data(badIndex + footer), fileSize: 100
            ) == nil
        )
    }

    // MARK: - Format naming and detection

    @Test
    func formatNames() {
        #expect(TarRootfs.Format.plain.fileExtension == "tar")
        #expect(TarRootfs.Format.gzip.fileExtension == "tar.gz")
        #expect(TarRootfs.Format.xz.fileExtension == "tar.xz")
        #expect(TarRootfs.Format.plain.dockerFileExtension == "docker.tar")
        #expect(TarRootfs.Format.gzip.dockerFileExtension == "docker.tar.gz")
        #expect(TarRootfs.Format.xz.dockerFileExtension == "docker.tar.xz")
        #expect(TarRootfs.Format.plain.bootFormat == "none")
        #expect(TarRootfs.Format.gzip.bootFormat == "gz")
        #expect(TarRootfs.Format.xz.bootFormat == "xz")
    }

    @Test
    func detectReadsMagicBytes() throws {
        #expect(
            try Self.detect(Self.entry(name: "etc/passwd")) == .plain
        )
        #expect(
            try Self.detect(Data([0x1F, 0x8B, 8, 0])) == .gzip
        )
        #expect(
            try Self.detect(Data([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00, 0]))
                == .xz
        )
        #expect(try Self.detect(Data("not an archive".utf8)) == nil)
        #expect(try Self.detect(Data()) == nil)
    }

    // MARK: - Docker manifest and whiteouts

    @Test
    func dockerManifestKeepsLayerOrderBaseFirst() throws {
        let json = """
            [
              {
                "Config": "blobs/sha256/aaa",
                "RepoTags": ["fedora-minimal:45"],
                "Layers": [
                  "blobs/sha256/base/layer.tar",
                  "blobs/sha256/mid/layer.tar",
                  "blobs/sha256/top/layer.tar"
                ],
                "LayerSources": {"sha256:base": {"mediaType": "x"}}
              }
            ]
            """
        let manifest = try TarRootfs.parseDockerManifest(Data(json.utf8))
        #expect(manifest?.configPath == "blobs/sha256/aaa")
        // layerPaths is already in application order; there is no
        // separate layersToApply step.
        #expect(
            manifest?.layerPaths == [
                "blobs/sha256/base/layer.tar",
                "blobs/sha256/mid/layer.tar",
                "blobs/sha256/top/layer.tar",
            ]
        )
    }

    @Test
    func nonDockerManifestParsesAsNil() throws {
        // A rootfs may carry an unrelated /manifest.json; only a
        // docker-shaped one (array, first object has Layers) counts.
        for json in [
            "not json",
            "[]",
            #"{"name": "some-app"}"#,
            #"[{"Config": "c", "RepoTags": []}]"#,  // no Layers key
        ] {
            let manifest = try TarRootfs.parseDockerManifest(Data(json.utf8))
            #expect(manifest == nil, "\(json)")
        }
    }

    @Test
    func dockerManifestRejectsUnusableInput() {
        // Docker-shaped but no usable Config/Layers: corrupt.
        for json in [
            #"[{"Config": "c", "Layers": []}]"#,  // no layers to boot
            #"[{"Layers": ["a/layer.tar"]}]"#,  // no Config
            #"[{"Config": "c", "Layers": [1]}]"#,  // layers not strings
        ] {
            #expect(
                Self.throwsCorrupt {
                    _ = try TarRootfs.parseDockerManifest(Data(json.utf8))
                },
                "\(json)"
            )
        }
        // Multi-image docker save is rejected outright; only a single
        // image can be a guest. (The assumed API parsed all images and
        // applied the first.)
        let twoImages = """
            [
              {"Config": "a", "Layers": ["a/layer.tar"]},
              {"Config": "b", "Layers": ["b/layer.tar"]}
            ]
            """
        #expect(Self.throwsUnsupported {
            _ = try TarRootfs.parseDockerManifest(Data(twoImages.utf8))
        })
        // Traversal in config/layer paths surfaces as unsafePath from
        // normalizedPath, before the charset check.
        for json in [
            #"[{"Config": "../c", "Layers": ["a/layer.tar"]}]"#,
            #"[{"Config": "c", "Layers": ["/abs/layer.tar"]}]"#,
            #"[{"Config": "c", "Layers": ["a/../../escape.tar"]}]"#,
        ] {
            #expect(
                Self.throwsUnsafePath {
                    _ = try TarRootfs.parseDockerManifest(Data(json.utf8))
                },
                "\(json)"
            )
        }
        // Plain-relative-path/charset violations are unsupported: the
        // guest's shell manifest parser relies on [A-Za-z0-9._/-]+ and
        // on the path needing no normalisation.
        for json in [
            #"[{"Config": "c", "Layers": ["./a/layer.tar"]}]"#,
            #"[{"Config": "c", "Layers": ["a//layer.tar"]}]"#,
            #"[{"Config": "c", "Layers": ["my layer.tar"]}]"#,
        ] {
            #expect(
                Self.throwsUnsupported {
                    _ = try TarRootfs.parseDockerManifest(Data(json.utf8))
                },
                "\(json)"
            )
        }
    }

    @Test
    func whiteoutClassification() {
        #expect(TarRootfs.whiteout(forNormalizedPath: "etc/passwd") == nil)
        #expect(TarRootfs.whiteout(forNormalizedPath: "etc/x.wh.y") == nil)
        #expect(TarRootfs.whiteout(forNormalizedPath: "etc/.wh.") == nil)
        #expect(TarRootfs.whiteout(forNormalizedPath: ".wh.") == nil)
        #expect(
            TarRootfs.whiteout(forNormalizedPath: "etc/.wh.passwd")
                == .delete(target: "etc/passwd")
        )
        #expect(
            TarRootfs.whiteout(forNormalizedPath: ".wh.passwd")
                == .delete(target: "passwd")
        )
        #expect(
            TarRootfs.whiteout(forNormalizedPath: "etc/.wh..wh..opq")
                == .opaque(directory: "etc")
        )
        #expect(
            TarRootfs.whiteout(forNormalizedPath: ".wh..wh..opq")
                == .opaque(directory: "")
        )
        // A file literally named like the opaque marker, one level
        // down, is the marker for its directory, not a deletion of
        // ".wh..opq".
        #expect(
            TarRootfs.whiteout(forNormalizedPath: "var/lib/.wh..wh..opq")
                == .opaque(directory: "var/lib")
        )
    }

    // MARK: - Whole-archive validation

    @Test
    func validateAcceptsAPlainRootfs() throws {
        var tar = Self.entry(name: "./", type: UInt8(ascii: "5"))
        tar += Self.entry(name: "./etc/", type: UInt8(ascii: "5"))
        tar += Self.entry(name: "./etc/passwd", payload: Data("root::\n".utf8))
        tar += Self.entry(name: "./sbin/init", payload: Data("init\n".utf8))
        tar += Self.entry(name: "./etc/.wh.old")
        tar += Data(count: 1024)

        let info = try Self.validate(tar)
        #expect(info.kind == .rootfs)
        #expect(info.format == .plain)
        // The "./" root entry is not counted; the rest are.
        #expect(info.entryCount == 4)
        #expect(info.unpackedBytes == 12)  // 7 + 5, regular files only
        #expect(info.stagingBytes == 0)
        #expect(info.layerCount == 1)
        #expect(info.whiteoutCount == 1)
        #expect(info.initPath == "sbin/init")
    }

    @Test
    func validateRejectsArchivesWithoutInit() {
        var tar = Self.entry(name: "etc/passwd", payload: Data("root::\n".utf8))
        tar += Data(count: 1024)
        #expect(Self.throwsNoInit {
            _ = try Self.validate(tar)
        })
        // An empty archive has no init either.
        #expect(Self.throwsNoInit {
            _ = try Self.validate(Data(count: 1024))
        })
        // A directory named sbin/init does not count…
        var directoryInit = Self.entry(name: "sbin/init/", type: UInt8(ascii: "5"))
        directoryInit += Data(count: 1024)
        #expect(Self.throwsNoInit {
            _ = try Self.validate(directoryInit)
        })
    }

    @Test
    func validateCountsASymlinkInit() throws {
        // …but a symlink does (merged-/usr rootfs: sbin/init ->
        // ../lib/systemd/systemd, and the absolute/relative target is
        // guest content, not traversal).
        var tar = Self.entry(
            name: "sbin/init", type: UInt8(ascii: "2"),
            link: "../lib/systemd/systemd"
        )
        tar += Self.entry(name: "etc/passwd", payload: Data("root::\n".utf8))
        tar += Data(count: 1024)
        let info = try Self.validate(tar)
        #expect(info.initPath == "sbin/init")
    }

    @Test
    func traversalIsRejectedByValidate() {
        // Entry path escaping the root.
        var tar = Self.entry(name: "../escape")
        tar += Self.entry(name: "sbin/init", payload: Data("init\n".utf8))
        tar += Data(count: 1024)
        #expect(Self.throwsUnsafePath {
            _ = try Self.validate(tar)
        })
        // Hardlink target escaping the root (symlink targets are
        // unrestricted; hardlink targets are extracted as root).
        var linkTar = Self.entry(name: "sbin/init", payload: Data("init\n".utf8))
        linkTar += Self.entry(
            name: "bin/ash", type: UInt8(ascii: "1"),
            link: "../../etc/shadow"
        )
        linkTar += Data(count: 1024)
        #expect(Self.throwsUnsafePath {
            _ = try Self.validate(linkTar)
        })
        // A hardlink with an empty target is unsafe too.
        var emptyLinkTar = Self.entry(
            name: "sbin/init", payload: Data("init\n".utf8)
        )
        emptyLinkTar += Self.entry(name: "bin/ash", type: UInt8(ascii: "1"))
        emptyLinkTar += Data(count: 1024)
        #expect(Self.throwsUnsafePath {
            _ = try Self.validate(emptyLinkTar)
        })
    }

    @Test
    func validateDockerReplaysLayersCumulatively() throws {
        // Init lives in the base layer; the top layer only adds an app
        // and whiteouts a base file. That is the normal shape and must
        // validate — init presence is cumulative across layers.
        var top = Self.entry(name: "etc/.wh.passwd")
        top += Self.entry(name: "usr/bin/app", payload: Data("app\n".utf8))
        top += Data(count: 1024)
        let fixture = Self.dockerArchive(topLayer: top)

        let info = try Self.validate(fixture.archive)
        #expect(info.kind == .docker)
        #expect(info.format == .plain)
        #expect(info.layerCount == 2)
        #expect(info.entryCount == 4)  // 2 base + 2 top
        #expect(info.unpackedBytes == 16)  // 5 + 7 base, 4 top
        #expect(info.stagingBytes == fixture.stagingBytes)
        #expect(info.whiteoutCount == 1)
        #expect(info.initPath == "sbin/init")
    }

    @Test
    func validateDockerRejectsWhiteoutedInitAndBadConfig() {
        // A later whiteout deleting init leaves nothing bootable.
        var top = Self.entry(name: "sbin/.wh.init")
        top += Data(count: 1024)
        #expect(Self.throwsNoInit {
            _ = try Self.validate(Self.dockerArchive(topLayer: top).archive)
        })
        // An opaque whiteout at the root hides the base layer's init.
        var opaqueTop = Self.entry(name: ".wh..wh..opq")
        opaqueTop += Self.entry(name: "usr/bin/app", payload: Data("app\n".utf8))
        opaqueTop += Data(count: 1024)
        #expect(Self.throwsNoInit {
            _ = try Self.validate(
                Self.dockerArchive(topLayer: opaqueTop).archive
            )
        })
        // A config naming another architecture is unsupported.
        var appTop = Self.entry(name: "usr/bin/app", payload: Data("app\n".utf8))
        appTop += Data(count: 1024)
        #expect(Self.throwsUnsupported {
            _ = try Self.validate(
                Self.dockerArchive(
                    topLayer: appTop,
                    config: #"{"architecture":"amd64","os":"linux"}"#
                ).archive
            )
        })
        // A whiteout aiming at ".." inside a layer is rejected, with
        // the layer named: validateLayer wraps the TarError as corrupt.
        var badWhiteoutTop = Self.entry(name: "etc/.wh...")
        badWhiteoutTop += Data(count: 1024)
        #expect(Self.throwsCorrupt {
            _ = try Self.validate(
                Self.dockerArchive(topLayer: badWhiteoutTop).archive
            )
        })
    }

    // MARK: - Fixture helpers

    /// A single-image docker-save archive: base layer with init, the
    /// given top layer, config, and manifest.json last (outer order
    /// need not match layer order). Returns the archive and the
    /// expected stagingBytes (outer regular-file total).
    private static func dockerArchive(
        topLayer: Data,
        config: String = #"{"architecture":"arm64","os":"linux"}"#
    ) -> (archive: Data, stagingBytes: UInt64) {
        var base = entry(name: "sbin/init", payload: Data("init\n".utf8))
        base += entry(name: "etc/passwd", payload: Data("root::\n".utf8))
        base += Data(count: 1024)
        let manifest = """
            [{"Config":"config.json","RepoTags":["app:latest"],\
            "Layers":["base/layer.tar","top/layer.tar"]}]
            """
        var archive = Data()
        archive += entry(name: "base/layer.tar", payload: base)
        archive += entry(name: "top/layer.tar", payload: topLayer)
        archive += entry(name: "config.json", payload: Data(config.utf8))
        archive += entry(name: "manifest.json", payload: Data(manifest.utf8))
        archive += Data(count: 1024)
        let staging = UInt64(
            base.count + topLayer.count + config.utf8.count
                + manifest.utf8.count
        )
        return (archive, staging)
    }

    private static func collectEntries(
        _ data: Data
    ) throws -> [TarArchiveReader.Entry] {
        let reader = TarArchiveReader(source: DataTarSource(data))
        var entries: [TarArchiveReader.Entry] = []
        while let entry = try reader.nextEntry() {
            entries.append(entry)
        }
        return entries
    }

    private static func collectAndDrain(
        _ data: Data
    ) throws -> [TarArchiveReader.Entry] {
        let reader = TarArchiveReader(source: DataTarSource(data))
        var entries: [TarArchiveReader.Entry] = []
        while let entry = try reader.nextEntry() {
            entries.append(entry)
        }
        try reader.drainSource()
        return entries
    }

    private static func validate(_ tar: Data) throws -> TarRootfs.Info {
        let url = try writeTempFile(tar)
        defer { try? FileManager.default.removeItem(at: url) }
        return try TarRootfs.validate(source: url, format: .plain) { _, _ in }
    }

    private static func detect(_ data: Data) throws -> TarRootfs.Format? {
        let url = try writeTempFile(data)
        defer { try? FileManager.default.removeItem(at: url) }
        return TarRootfs.detect(source: url)
    }

    private static func writeTempFile(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tarrootfs-tests-\(UUID().uuidString)")
        try data.write(to: url)
        return url
    }

    private static func headerNumber(_ field: [UInt8]) throws -> UInt64 {
        try TarRootfs.headerNumber(field, 0..<field.count, field: "size")
    }

    // TarError is not Equatable, so case checks go through pattern
    // matching instead of #expect(throws: <value>).
    private static func throwsCorrupt(_ body: () throws -> Void) -> Bool {
        throwsTarError(body) {
            error in if case .corrupt(_) = error { return true }; return false
        }
    }

    private static func throwsUnsupported(_ body: () throws -> Void) -> Bool {
        throwsTarError(body) {
            error in if case .unsupported(_) = error { return true }; return false
        }
    }

    private static func throwsUnsafePath(_ body: () throws -> Void) -> Bool {
        throwsTarError(body) {
            error in if case .unsafePath(_) = error { return true }; return false
        }
    }

    private static func throwsNoInit(_ body: () throws -> Void) -> Bool {
        throwsTarError(body) {
            error in if case .noInit(_) = error { return true }; return false
        }
    }

    private static func throwsTarError(
        _ body: () throws -> Void,
        matching: (TarRootfs.TarError) -> Bool
    ) -> Bool {
        do {
            try body()
            return false
        } catch let error as TarRootfs.TarError {
            return matching(error)
        } catch {
            return false
        }
    }

    /// One 512-byte header plus its payload, padded to a block
    /// boundary. `declaredSize` overrides the header size field (pax
    /// and truncation tests), while the payload written stays
    /// `payload`.
    private static func entry(
        name: String,
        payload: Data = Data(),
        type: UInt8 = UInt8(ascii: "0"),
        link: String = "",
        prefix: String = "",
        declaredSize: UInt64? = nil
    ) -> Data {
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ string: String, at offset: Int, width: Int) {
            for (index, byte) in Array(string.utf8).prefix(width).enumerated() {
                header[offset + index] = byte
            }
        }
        put(name, at: 0, width: 100)
        put("0000644\0", at: 100, width: 8)  // mode
        put("0000000\0", at: 108, width: 8)  // uid
        put("0000000\0", at: 116, width: 8)  // gid
        put(
            String(format: "%011o\0", Int(declaredSize ?? UInt64(payload.count))),
            at: 124, width: 12
        )
        put("00000000000\0", at: 136, width: 12)  // mtime
        header[156] = type
        put(link, at: 157, width: 100)
        put("ustar\0", at: 257, width: 6)
        put("00", at: 263, width: 2)
        put(prefix, at: 345, width: 155)
        var data = Data(header)
        data += payload
        let padding = (512 - payload.count % 512) % 512
        data += Data(count: padding)
        return withFixedChecksum(data)
    }

    /// Rewrites the checksum field of the first header block in `data`
    /// so it verifies, leaving payload and padding untouched.
    private static func withFixedChecksum(_ data: Data) -> Data {
        var bytes = [UInt8](data)
        for index in 148..<156 { bytes[index] = UInt8(ascii: " ") }
        let checksum = bytes.prefix(512).reduce(0) { $0 + Int($1) }
        let field = Array(String(format: "%06o\0 ", checksum).utf8)
        for (index, byte) in field.enumerated() {
            bytes[148 + index] = byte
        }
        return Data(bytes)
    }

    /// One pax record; the length prefix counts itself.
    private static func paxRecord(key: String, value: String) -> Data {
        let body = "\(key)=\(value)\n"
        var length = body.utf8.count + 2
        while "\(length) ".utf8.count + body.utf8.count != length {
            length = "\(length) ".utf8.count + body.utf8.count
        }
        return Data("\(length) \(body)".utf8)
    }
}
