// SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Foundation
import SwiftUI

/// Pulls a container image straight from a registry and stores it in
/// Documents as a `.docker.tar` guest, so a pasted `docker pull …` (or
/// `docker run …`, `podman pull …`, or a bare image reference) becomes a
/// bootable rootfs without a Docker host in between.
///
/// The pull is anonymous Registry HTTP API v2: a Bearer challenge is
/// answered with a token request (no credentials, so private images fail
/// with a clear error), a manifest list / OCI index is resolved to its
/// `linux/arm64` entry, and the config and layer blobs are downloaded to
/// temp files and streamed into an uncompressed docker-save tar —
/// `manifest.json`, the config JSON, layers as `<i>/layer.tar` kept
/// byte-for-byte (gzip layers stay gzipped), plus `kernarium/layers.list`
/// (`<path> gz|none` per line) for the guest `/init`, which unpacks each
/// layer in order. Blobs are never loaded whole; layer digests are
/// verified while they are copied into the archive.
enum DockerPull {
    enum PullError: LocalizedError {
        case invalidCommand(String)
        case invalidReference(String)
        case unsupported(String)
        case registry(String)
        case network(String)
        case corrupt(String)
        case insufficientSpace(needed: UInt64, available: UInt64)

        var errorDescription: String? {
            switch self {
            case .invalidCommand(let detail):
                "That command is not understood: \(detail)"
            case .invalidReference(let detail):
                "That is not a valid image reference: \(detail)"
            case .unsupported(let detail):
                "This image is not supported: \(detail)"
            case .registry(let detail):
                detail
            case .network(let detail):
                "The pull failed: \(detail)"
            case .corrupt(let detail):
                "The registry sent something unusable: \(detail)"
            case .insufficientSpace(let needed, let available):
                "Not enough free space to pull: this needs about "
                    + "\(Self.formatBytes(needed)) free, but only "
                    + "\(Self.formatBytes(available)) is available. "
                    + "Free up space and try again."
            }
        }

        private static func formatBytes(_ bytes: UInt64) -> String {
            ByteCountFormatter.string(
                fromByteCount: Int64(clamping: bytes), countStyle: .file
            )
        }
    }

    /// A parsed image reference, normalised the way Docker does: a bare
    /// name is Docker Hub (`alpine` → `library/alpine`), the tag defaults
    /// to `latest`, and a digest, when present, is what gets fetched.
    struct ImageReference: Equatable, Sendable {
        /// Registry API host, with port when given (`ghcr.io`,
        /// `registry-1.docker.io`, `localhost:5000`).
        let registryHost: String
        /// Host as the user wrote it, for display and `RepoTags`; nil for
        /// Docker Hub, whose references carry no host.
        let displayRegistry: String?
        let repository: String
        let tag: String?
        let digest: String?

        var isDockerHub: Bool { displayRegistry == nil }

        /// What the manifest endpoint is asked for.
        var manifestReference: String { digest ?? tag ?? "latest" }

        /// `alpine`, `user/image`, or `ghcr.io/owner/image`.
        var displayRepository: String {
            if let displayRegistry {
                return "\(displayRegistry)/\(repository)"
            }
            if repository.hasPrefix("library/") {
                return String(repository.dropFirst("library/".count))
            }
            return repository
        }

        /// The `RepoTags` entry for the assembled archive.
        var repoTag: String {
            if tag == nil, let digest {
                return "\(displayRepository)@\(digest)"
            }
            return "\(displayRepository):\(tag ?? "latest")"
        }

        /// Filename stem for the guest: kernel-command-line safe (no
        /// spaces, colons, commas or quotes), e.g. `alpine-latest` or
        /// `ghcr.io-owner-image-1.2.3`.
        var guestBaseName: String {
            var parts: [String] = []
            if let displayRegistry { parts.append(displayRegistry) }
            parts.append(repository)
            if let tag {
                parts.append(tag)
            } else if let digest {
                parts.append(String(digest.split(separator: ":").last ?? ""))
            } else {
                parts.append("latest")
            }
            let joined = parts.joined(separator: "-")
            let cleaned = joined.unicodeScalars.map { scalar -> Character in
                if CharacterSet.alphanumerics.contains(scalar)
                    || scalar == "." || scalar == "-" || scalar == "_"
                {
                    return Character(scalar)
                }
                return "-"
            }
            var result = String(cleaned)
            while result.contains("--") {
                result = result.replacingOccurrences(of: "--", with: "-")
            }
            result = result.trimmingCharacters(
                in: CharacterSet(charactersIn: "-.")
            )
            if result.count > 80 {
                result = String(result.prefix(80)).trimmingCharacters(
                    in: CharacterSet(charactersIn: "-.")
                )
            }
            return result.isEmpty ? "docker-image" : result
        }
    }

    // MARK: - Command parsing

    /// Parses `docker pull <image>`, `docker run [flags] <image> [cmd…]`,
    /// `docker save <image>`, the `podman`/`nerdctl` spellings, or a bare
    /// image reference into the image to pull. Run/save only name the
    /// image here: the guest boots the image's rootfs, so the container
    /// command and flags have no host-side meaning beyond `--platform`,
    /// which must name the arm64 guest.
    static func parseCommand(_ input: String) throws -> ImageReference {
        var tokens = try tokenize(input)
        // `sudo docker pull …` and `FOO=bar docker pull …` paste cleanly.
        while let first = tokens.first,
            first == "sudo" || isEnvironmentAssignment(first)
        {
            tokens.removeFirst()
        }
        guard let first = tokens.first else {
            throw PullError.invalidCommand(
                "enter a command such as `docker pull alpine:latest`, "
                    + "or just an image name."
            )
        }
        let program = (first as NSString).lastPathComponent
        guard ["docker", "podman", "nerdctl"].contains(program) else {
            guard tokens.count == 1 else {
                throw PullError.invalidCommand(
                    "expected `docker pull <image>`, `docker run … <image>`, "
                        + "or a single image reference such as "
                        + "`ghcr.io/owner/image:tag`."
                )
            }
            return try parseReference(first)
        }
        var arguments = Array(tokens.dropFirst())
        // `docker image pull …` / `docker container run …` spellings.
        if let head = arguments.first, head == "image" || head == "container" {
            arguments.removeFirst()
        }
        guard let subcommand = arguments.first else {
            throw PullError.invalidCommand(
                "`\(program)` needs a subcommand: pull, run or save."
            )
        }
        let rest = Array(arguments.dropFirst())
        let parsed: ParsedArguments
        switch subcommand {
        case "pull":
            parsed = try parseArguments(
                rest, spec: .pull, command: "\(program) pull",
                stopAtImage: false
            )
        case "save":
            parsed = try parseArguments(
                rest, spec: .save, command: "\(program) save",
                stopAtImage: false
            )
        case "run":
            parsed = try parseArguments(
                rest, spec: .run, command: "\(program) run",
                stopAtImage: true
            )
        default:
            throw PullError.invalidCommand(
                "`\(program) \(subcommand)` does not name an image to pull; "
                    + "use pull, run or save, or paste the image reference."
            )
        }
        if subcommand != "run", !parsed.extra.isEmpty {
            throw PullError.invalidCommand(
                "`\(program) \(subcommand)` takes one image here; "
                    + "pull them one at a time."
            )
        }
        if let platform = parsed.platform {
            try checkPlatform(platform)
        }
        return try parseReference(parsed.image)
    }

    private static func checkPlatform(_ platform: String) throws {
        let normalised = platform.lowercased()
        guard
            ["linux/arm64", "linux/arm64/v8", "arm64"].contains(normalised)
        else {
            throw PullError.unsupported(
                "platform \(platform): the guest is linux/arm64, so only "
                    + "an arm64 variant of the image can boot."
            )
        }
    }

    private static func isEnvironmentAssignment(_ token: String) -> Bool {
        guard let equals = token.firstIndex(of: "="), equals != token.startIndex
        else { return false }
        let name = token[..<equals]
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
            && !(name.first?.isNumber ?? false)
    }

    /// Shell-ish splitting: single and double quotes group, backslash
    /// escapes, so a pasted command line survives intact.
    private static func tokenize(_ input: String) throws -> [String] {
        var tokens: [String] = []
        var current = ""
        var hasCurrent = false
        var quote: Character?
        var escaped = false
        for character in input {
            if escaped {
                current.append(character)
                hasCurrent = true
                escaped = false
                continue
            }
            if let active = quote {
                if character == active {
                    quote = nil
                } else if character == "\\", active == "\"" {
                    escaped = true
                } else {
                    current.append(character)
                }
                continue
            }
            switch character {
            case "'", "\"":
                quote = character
                hasCurrent = true
            case "\\":
                escaped = true
                hasCurrent = true
            case " ", "\t", "\n", "\r":
                if hasCurrent {
                    tokens.append(current)
                    current = ""
                    hasCurrent = false
                }
            default:
                current.append(character)
                hasCurrent = true
            }
        }
        if escaped { current.append("\\") }
        guard quote == nil else {
            throw PullError.invalidCommand("a quote is not closed.")
        }
        if hasCurrent { tokens.append(current) }
        return tokens
    }

    private struct FlagSpec {
        var valueLong: Set<String>
        var boolLong: Set<String>
        var valueShort: Set<Character>
        var boolShort: Set<Character>

        static let pull = FlagSpec(
            valueLong: ["platform"],
            boolLong: ["quiet", "disable-content-trust", "help"],
            valueShort: [],
            boolShort: ["q", "h"]
        )
        static let save = FlagSpec(
            valueLong: ["output", "platform"],
            boolLong: ["quiet", "help"],
            valueShort: ["o"],
            boolShort: ["q", "h"]
        )
        static let run = FlagSpec(
            valueLong: [
                "add-host", "annotation", "attach", "blkio-weight", "cap-add",
                "cap-drop", "cgroup-parent", "cgroupns", "cidfile",
                "cpu-period", "cpu-quota", "cpu-rt-period", "cpu-rt-runtime",
                "cpu-shares", "cpus", "cpuset-cpus", "cpuset-mems",
                "detach-keys", "device", "device-cgroup-rule",
                "device-read-bps", "device-read-iops", "device-write-bps",
                "device-write-iops", "dns", "dns-option", "dns-search",
                "domainname", "entrypoint", "env", "env-file", "expose",
                "gpus", "group-add", "health-cmd", "health-interval",
                "health-retries", "health-start-interval",
                "health-start-period", "health-timeout", "hostname", "ip",
                "ip6", "ipc", "isolation", "kernel-memory", "label",
                "label-file", "link", "log-driver", "log-opt",
                "mac-address", "memory", "memory-reservation",
                "memory-swap", "memory-swappiness", "mount", "name",
                "net", "net-alias", "network", "network-alias",
                "oom-score-adj", "pid", "pids-limit", "platform",
                "publish", "pull", "restart", "runtime", "security-opt",
                "shm-size", "stop-signal", "stop-timeout", "storage-opt",
                "sysctl", "tmpfs", "ulimit", "user", "userns", "uts",
                "volume", "volume-driver", "volumes-from", "workdir",
            ],
            boolLong: [
                "detach", "help", "init", "interactive", "no-healthcheck",
                "oom-kill-disable", "privileged", "publish-all",
                "read-only", "rm", "sig-proxy", "tty",
            ],
            valueShort: ["a", "c", "e", "h", "l", "m", "p", "u", "v", "w"],
            boolShort: ["d", "i", "P", "t"]
        )
    }

    private struct ParsedArguments {
        var image: String
        var platform: String?
        var extra: [String]
    }

    /// Finds the image positional among flags. For `run` everything after
    /// the image is the container command and is returned untouched in
    /// `extra`; for pull/save flags may follow the image, so scanning
    /// continues and further positionals land in `extra`. An unknown flag
    /// is an error rather than a guess: treating a value flag as boolean
    /// would mistake its value for the image.
    private static func parseArguments(
        _ arguments: [String],
        spec: FlagSpec,
        command: String,
        stopAtImage: Bool
    ) throws -> ParsedArguments {
        var image: String?
        var platform: String?
        var extra: [String] = []
        var index = 0
        var flagsEnded = false
        func flagValue(
            inline: String?, flag: String
        ) throws -> String {
            if let inline { return inline }
            guard index + 1 < arguments.count else {
                throw PullError.invalidCommand(
                    "`\(flag)` in `\(command)` needs a value."
                )
            }
            index += 1
            return arguments[index]
        }
        while index < arguments.count {
            let token = arguments[index]
            defer { index += 1 }
            if flagsEnded || !token.hasPrefix("-") || token == "-" {
                if image == nil {
                    image = token
                    if stopAtImage {
                        if index + 1 < arguments.count {
                            extra = Array(arguments[(index + 1)...])
                        }
                        index = arguments.count
                    }
                } else {
                    extra.append(token)
                }
                continue
            }
            if token == "--" {
                flagsEnded = true
                continue
            }
            if token.hasPrefix("--") {
                let body = token.dropFirst(2)
                let name: String
                var inline: String?
                if let equals = body.firstIndex(of: "=") {
                    name = String(body[..<equals])
                    inline = String(body[body.index(after: equals)...])
                } else {
                    name = String(body)
                }
                if spec.valueLong.contains(name) {
                    let value = try flagValue(
                        inline: inline, flag: "--\(name)"
                    )
                    if name == "platform" { platform = value }
                } else if spec.boolLong.contains(name) {
                    continue
                } else if name == "all-tags" {
                    throw PullError.unsupported(
                        "`--all-tags`: pull one tag at a time."
                    )
                } else {
                    throw PullError.invalidCommand(
                        "unknown flag `--\(name)` in `\(command)`; paste "
                            + "just the image reference if it is in the way."
                    )
                }
                continue
            }
            // Short flags, possibly clustered (`-it`, `-p8080:80`).
            let cluster = Array(token.dropFirst())
            var position = 0
            while position < cluster.count {
                let flag = cluster[position]
                if spec.boolShort.contains(flag) {
                    position += 1
                    continue
                }
                if spec.valueShort.contains(flag) {
                    let rest = String(cluster[(position + 1)...])
                    let inline =
                        rest.isEmpty
                        ? nil
                        : String(rest.drop(while: { $0 == "=" }))
                    _ = try flagValue(inline: inline, flag: "-\(flag)")
                    position = cluster.count
                    continue
                }
                if flag == "a", command.hasSuffix("pull") {
                    throw PullError.unsupported(
                        "`-a/--all-tags`: pull one tag at a time."
                    )
                }
                throw PullError.invalidCommand(
                    "unknown flag `-\(flag)` in `\(command)`; paste just "
                        + "the image reference if it is in the way."
                )
            }
        }
        guard let image else {
            throw PullError.invalidCommand(
                "`\(command)` needs an image, such as `alpine:latest`."
            )
        }
        return ParsedArguments(image: image, platform: platform, extra: extra)
    }

    // MARK: - Reference parsing

    static func parseReference(_ raw: String) throws -> ImageReference {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for scheme in ["https://", "http://", "docker://"] {
            if text.lowercased().hasPrefix(scheme) {
                text = String(text.dropFirst(scheme.count))
                break
            }
        }
        guard !text.isEmpty else {
            throw PullError.invalidReference("the reference is empty.")
        }
        var digest: String?
        if let at = text.firstIndex(of: "@") {
            digest = String(text[text.index(after: at)...])
            text = String(text[..<at])
            try validateDigest(digest ?? "")
        }
        // A tag colon sits after the last slash; a colon before it is a
        // registry port.
        var tag: String?
        let lastSlash = text.lastIndex(of: "/")
        if let colon = text.lastIndex(of: ":"),
            lastSlash == nil || colon > (lastSlash ?? text.startIndex)
        {
            tag = String(text[text.index(after: colon)...])
            text = String(text[..<colon])
            try validateTag(tag ?? "")
        }
        var components = text.split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        guard components.allSatisfy({ !$0.isEmpty }) else {
            throw PullError.invalidReference(
                "`\(raw)` has an empty path component."
            )
        }
        var registryHost = "registry-1.docker.io"
        var displayRegistry: String?
        if let first = components.first,
            first.contains(".") || first.contains(":") || first == "localhost"
        {
            let host = first.lowercased()
            components.removeFirst()
            if ["docker.io", "index.docker.io", "registry-1.docker.io"]
                .contains(host)
            {
                registryHost = "registry-1.docker.io"
            } else {
                try validateRegistryHost(host)
                registryHost = host
                displayRegistry = host
            }
        }
        guard !components.isEmpty else {
            throw PullError.invalidReference(
                "`\(raw)` names a registry but no image."
            )
        }
        if displayRegistry == nil, components.count == 1 {
            components.insert("library", at: 0)
        }
        let repository = components.joined(separator: "/")
        try validateRepository(repository, raw: raw)
        return ImageReference(
            registryHost: registryHost,
            displayRegistry: displayRegistry,
            repository: repository,
            tag: tag,
            digest: digest
        )
    }

    private static func validateRepository(
        _ repository: String, raw: String
    ) throws {
        if repository != repository.lowercased() {
            throw PullError.invalidReference(
                "repository names are lowercase: `\(raw)`."
            )
        }
        let allowed = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789._/-"
        )
        guard repository.unicodeScalars.allSatisfy(allowed.contains),
            !repository.hasPrefix("/"), !repository.hasSuffix("/"),
            !repository.contains("//"), !repository.contains("..")
        else {
            throw PullError.invalidReference(
                "`\(raw)` contains characters a repository name cannot."
            )
        }
        for component in repository.split(separator: "/") {
            guard let first = component.first, let last = component.last,
                first.isLetter || first.isNumber,
                last.isLetter || last.isNumber
            else {
                throw PullError.invalidReference(
                    "`\(raw)` has a path component starting or ending "
                        + "with a separator."
                )
            }
        }
    }

    private static func validateTag(_ tag: String) throws {
        let allowed = CharacterSet(
            charactersIn:
                "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-"
        )
        guard !tag.isEmpty, tag.count <= 128,
            let first = tag.first, first.isLetter || first.isNumber || first == "_",
            tag.unicodeScalars.allSatisfy(allowed.contains)
        else {
            throw PullError.invalidReference("tag `\(tag)` is not valid.")
        }
    }

    private static func validateDigest(_ digest: String) throws {
        let parts = digest.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            throw PullError.invalidReference(
                "digest `\(digest)` is not `algorithm:hex`."
            )
        }
        let algorithm = String(parts[0])
        let hex = String(parts[1])
        let hexAllowed = CharacterSet(charactersIn: "0123456789abcdef")
        guard ["sha256", "sha512"].contains(algorithm),
            hex.unicodeScalars.allSatisfy(hexAllowed.contains),
            hex.count == (algorithm == "sha256" ? 64 : 128)
        else {
            throw PullError.invalidReference(
                "digest `\(digest)` is not a sha256/sha512 digest."
            )
        }
    }

    private static func validateRegistryHost(_ host: String) throws {
        var name = host
        if let colon = host.lastIndex(of: ":") {
            let port = host[host.index(after: colon)...]
            name = String(host[..<colon])
            guard !port.isEmpty, port.allSatisfy(\.isNumber),
                let value = Int(port), (1...65535).contains(value)
            else {
                throw PullError.invalidReference(
                    "registry `\(host)` has an invalid port."
                )
            }
        }
        let allowed = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-"
        )
        guard !name.isEmpty,
            name.unicodeScalars.allSatisfy(allowed.contains),
            !name.hasPrefix("."), !name.hasSuffix("."),
            !name.contains("..")
        else {
            throw PullError.invalidReference(
                "registry `\(host)` is not a valid host name."
            )
        }
    }
}

// MARK: - Pulling

extension DockerPull {
    /// Pulls the image a command or reference names into `documents` and
    /// returns the guest filename (`<sanitized>.docker.tar`). Re-pulling
    /// the same image replaces the archive; the replacement is assembled
    /// beside the old file and swapped in only once complete and
    /// digest-verified, so a failed pull leaves the old guest intact.
    /// `progress` reports 0...1 with a stage description.
    static func pull(
        command: String,
        documents: URL = RootfsImage.documentsDirectory,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> String {
        try await pull(
            reference: parseCommand(command),
            documents: documents,
            progress: progress
        )
    }

    static func pull(
        reference: ImageReference,
        documents: URL = RootfsImage.documentsDirectory,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> String {
        progress(0.01, "Resolving \(reference.repoTag)…")
        let client = RegistryClient(reference: reference)
        defer { client.finish() }
        let manifest = try await resolveManifest(
            client: client, reference: reference
        )
        guard let config = manifest.config else {
            throw PullError.unsupported(
                "\(reference.repoTag) has no image config; it may be an "
                    + "artifact (chart, attestation) rather than a "
                    + "container image."
            )
        }
        let layers = (manifest.layers ?? []).filter { $0.size > 0 }
        guard !layers.isEmpty else {
            throw PullError.unsupported(
                "\(reference.repoTag) has no filesystem layers to boot."
            )
        }
        for layer in layers {
            try checkLayerMediaType(layer.mediaType)
            try validateDigest(layer.digest)
        }
        try validateDigest(config.digest)

        let totalBytes = config.size + layers.reduce(Int64(0)) { $0 + $1.size }
        try checkFreeSpace(
            needed: UInt64(max(totalBytes, 0)) * 2 + (64 << 20),
            in: documents
        )

        let fileManager = FileManager.default
        let temporary = fileManager.temporaryDirectory.appendingPathComponent(
            "kernarium-docker-\(UUID().uuidString)", isDirectory: true
        )
        try fileManager.createDirectory(
            at: temporary, withIntermediateDirectories: true
        )
        defer { try? fileManager.removeItem(at: temporary) }

        // Config first: its architecture check fails an amd64-only image
        // before gigabytes of layers download.
        var completedBytes: Int64 = 0
        let configFile = temporary.appendingPathComponent("config.json")
        try await downloadBlob(
            client: client, descriptor: config, to: configFile,
            baseBytes: completedBytes, totalBytes: totalBytes,
            label: "image config", progress: progress
        )
        completedBytes += config.size
        let configData = try readConfig(configFile)
        try checkConfigArchitecture(configData, reference: reference)

        var layerFiles: [URL] = []
        var layerFormats: [String] = []
        for (offset, layer) in layers.enumerated() {
            try Task.checkCancellation()
            let destination = temporary.appendingPathComponent(
                "layer-\(offset).tar"
            )
            try await downloadBlob(
                client: client, descriptor: layer, to: destination,
                baseBytes: completedBytes, totalBytes: totalBytes,
                label: "layer \(offset + 1) of \(layers.count)",
                progress: progress
            )
            completedBytes += layer.size
            layerFormats.append(try layerFormat(of: destination))
            layerFiles.append(destination)
        }

        let filename = "\(reference.guestBaseName).docker.tar"
        progress(0.9, "Assembling \(filename)…")
        try assemble(
            reference: reference,
            config: config,
            configData: configData,
            layers: layers,
            layerFiles: layerFiles,
            layerFormats: layerFormats,
            filename: filename,
            documents: documents,
            totalBytes: totalBytes,
            progress: progress
        )
        progress(1, "Done")
        return filename
    }

    /// Fetches a manifest, following a manifest list / OCI index to its
    /// `linux/arm64` entry (attestation entries, whose platform is
    /// `unknown/unknown`, never match).
    private static func resolveManifest(
        client: RegistryClient,
        reference: ImageReference
    ) async throws -> RegistryManifest {
        var manifestReference = reference.manifestReference
        for _ in 0..<4 {
            try Task.checkCancellation()
            let data = try await client.manifest(reference: manifestReference)
            let manifest: RegistryManifest
            do {
                manifest = try JSONDecoder().decode(
                    RegistryManifest.self, from: data
                )
            } catch {
                throw PullError.corrupt(
                    "the manifest for \(reference.repoTag) is not valid "
                        + "JSON (\(error.localizedDescription))."
                )
            }
            guard let entries = manifest.manifests, !entries.isEmpty else {
                return manifest
            }
            let candidates = entries.filter { entry in
                entry.platform?.os == "linux"
                    && entry.platform?.architecture == "arm64"
                    && entry.annotations?["vnd.docker.reference.type"]
                        != "attestation-manifest"
            }
            // A lone entry with no platform is followed as-is; the
            // config architecture check still guards the guest.
            let fallback =
                entries.count == 1 && entries[0].platform == nil
                ? entries[0] : nil
            guard
                let chosen = candidates.sorted(by: { lhs, rhs in
                    variantRank(lhs.platform?.variant)
                        < variantRank(rhs.platform?.variant)
                }).first ?? fallback
            else {
                let platforms = Set(
                    entries.compactMap { entry -> String? in
                        guard let platform = entry.platform,
                            let os = platform.os,
                            let architecture = platform.architecture
                        else { return nil }
                        return "\(os)/\(architecture)"
                    }
                ).sorted().joined(separator: ", ")
                throw PullError.unsupported(
                    "\(reference.repoTag) has no linux/arm64 variant"
                        + (platforms.isEmpty
                            ? "."
                            : " (it offers \(platforms)).")
                )
            }
            try validateDigest(chosen.digest)
            manifestReference = chosen.digest
        }
        throw PullError.corrupt(
            "the manifest for \(reference.repoTag) nests indexes too deeply."
        )
    }

    private static func variantRank(_ variant: String?) -> Int {
        switch variant {
        case nil, "", "v8": 0
        default: 1
        }
    }

    private static func checkLayerMediaType(_ mediaType: String?) throws {
        guard let mediaType, !mediaType.isEmpty else { return }
        let lowered = mediaType.lowercased()
        if lowered.contains("zstd") {
            throw PullError.unsupported(
                "a layer is zstd-compressed; the guest unpacks gzip and "
                    + "uncompressed layers only."
            )
        }
        if lowered.contains("foreign") || lowered.contains("nondistributable") {
            throw PullError.unsupported(
                "a layer is a foreign/nondistributable layer "
                    + "(\(mediaType)), which cannot be pulled."
            )
        }
        if !lowered.contains("tar") {
            throw PullError.unsupported(
                "a layer is \(mediaType), not a rootfs tar; this is "
                    + "probably not a container image."
            )
        }
    }

    private static func downloadBlob(
        client: RegistryClient,
        descriptor: RegistryDescriptor,
        to destination: URL,
        baseBytes: Int64,
        totalBytes: Int64,
        label: String,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let size = ByteCountFormatter.string(
            fromByteCount: descriptor.size, countStyle: .file
        )
        progress(
            downloadFraction(base: baseBytes, written: 0, total: totalBytes),
            "Downloading \(label) (\(size))…"
        )
        try await client.downloadBlob(digest: descriptor.digest, to: destination) {
            written, _ in
            progress(
                downloadFraction(
                    base: baseBytes, written: written, total: totalBytes
                ),
                "Downloading \(label) (\(size))…"
            )
        }
        let attributes = try FileManager.default.attributesOfItem(
            atPath: destination.path
        )
        let actual = (attributes[.size] as? NSNumber)?.int64Value ?? -1
        guard actual == descriptor.size else {
            throw PullError.corrupt(
                "\(label) arrived as \(actual) bytes, "
                    + "the manifest says \(descriptor.size)."
            )
        }
    }

    /// Downloads occupy 0.05...0.9 of the bar, weighted by blob size.
    private static func downloadFraction(
        base: Int64, written: Int64, total: Int64
    ) -> Double {
        guard total > 0 else { return 0.05 }
        let fraction = Double(base + written) / Double(total)
        return 0.05 + 0.85 * min(max(fraction, 0), 1)
    }

    private static func readConfig(_ url: URL) throws -> Data {
        let data = try Data(contentsOf: url)
        guard data.count <= 32 << 20 else {
            throw PullError.corrupt("the image config is implausibly large.")
        }
        return data
    }

    private static func checkConfigArchitecture(
        _ configData: Data, reference: ImageReference
    ) throws {
        guard
            let object = try? JSONSerialization.jsonObject(with: configData),
            let config = object as? [String: Any]
        else {
            throw PullError.corrupt("the image config is not valid JSON.")
        }
        if let os = config["os"] as? String, os != "linux" {
            throw PullError.unsupported(
                "\(reference.repoTag) is a \(os) image; the guest is Linux."
            )
        }
        if let architecture = config["architecture"] as? String,
            architecture != "arm64"
        {
            throw PullError.unsupported(
                "\(reference.repoTag) is \(architecture); the guest is "
                    + "linux/arm64, so only an arm64 variant can boot."
            )
        }
    }

    /// `gz` or `none` for `kernarium/layers.list`, from the blob's magic
    /// bytes rather than its declared media type.
    private static func layerFormat(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let magic = Array(try handle.read(upToCount: 6) ?? Data())
        if magic.count >= 2, magic[0] == 0x1f, magic[1] == 0x8b {
            return "gz"
        }
        if magic.count >= 6,
            Array(magic[0..<6]) == [0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00]
        {
            throw PullError.unsupported(
                "a layer is xz-compressed; the guest unpacks gzip and "
                    + "uncompressed layers only."
            )
        }
        if magic.count >= 4,
            Array(magic[0..<4]) == [0x28, 0xb5, 0x2f, 0xfd]
        {
            throw PullError.unsupported(
                "a layer is zstd-compressed; the guest unpacks gzip and "
                    + "uncompressed layers only."
            )
        }
        return "none"
    }

    private static func checkFreeSpace(needed: UInt64, in documents: URL) throws {
        // Peak use is the downloaded blobs plus the assembled archive
        // beside them; `needed` already accounts for both.
        guard
            let values = try? documents.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey
            ]),
            let available = values.volumeAvailableCapacityForImportantUsage
        else { return }
        guard available >= 0, UInt64(available) >= needed else {
            throw PullError.insufficientSpace(
                needed: needed, available: UInt64(max(available, 0))
            )
        }
    }

    /// Streams the docker-save tar to a partial file in Documents,
    /// verifying each blob's digest as it is copied, then swaps it over
    /// any previous pull of the same image.
    private static func assemble(
        reference: ImageReference,
        config: RegistryDescriptor,
        configData: Data,
        layers: [RegistryDescriptor],
        layerFiles: [URL],
        layerFormats: [String],
        filename: String,
        documents: URL,
        totalBytes: Int64,
        progress: @escaping @Sendable (Double, String) -> Void
    ) throws {
        let fileManager = FileManager.default
        let destination = documents.appendingPathComponent(filename)
        let partial = documents.appendingPathComponent(
            ".\(filename).partial-\(UUID().uuidString)"
        )
        var finished = false
        defer {
            if !finished { try? fileManager.removeItem(at: partial) }
        }

        let configName =
            "\(config.digest.split(separator: ":").last ?? "config").json"
        let layerPaths = layers.indices.map { "\($0)/layer.tar" }
        let manifestObject: [[String: Any]] = [[
            "Config": configName,
            "Layers": layerPaths,
            "RepoTags": [reference.repoTag],
        ]]
        let manifestData = try JSONSerialization.data(
            withJSONObject: manifestObject, options: [.sortedKeys]
        )
        let layersList = zip(layerPaths, layerFormats)
            .map { "\($0) \($1)\n" }.joined()

        let writer = try TarWriter(url: partial)
        try writer.appendData(manifestData, name: "manifest.json")
        try verifyDigest(of: configData, descriptor: config, label: "config")
        try writer.appendData(configData, name: configName)
        try writer.appendDirectory("kernarium")
        try writer.appendData(
            Data(layersList.utf8), name: "kernarium/layers.list"
        )
        var copiedBytes: Int64 = config.size
        for (offset, layer) in layers.enumerated() {
            try Task.checkCancellation()
            try writer.appendDirectory("\(offset)")
            let base = copiedBytes
            let hex = try writer.appendFile(
                at: layerFiles[offset],
                name: layerPaths[offset],
                size: UInt64(layer.size),
                digestAlgorithm: String(layer.digest.split(separator: ":")[0])
            ) { written in
                let fraction =
                    totalBytes > 0
                    ? Double(base + written) / Double(totalBytes) : 1
                progress(
                    0.9 + 0.1 * min(max(fraction, 0), 1),
                    "Assembling \(filename)…"
                )
            }
            try verifyDigest(
                hex: hex, descriptor: layer, label: "layer \(offset + 1)"
            )
            copiedBytes += layer.size
        }
        try writer.finish()

        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(
                destination, withItemAt: partial
            )
        } else {
            try fileManager.moveItem(at: partial, to: destination)
        }
        finished = true
    }

    private static func verifyDigest(
        of data: Data, descriptor: RegistryDescriptor, label: String
    ) throws {
        let hex: String
        if descriptor.digest.hasPrefix("sha512:") {
            hex = SHA512.hash(data: data).map {
                String(format: "%02x", $0)
            }.joined()
        } else {
            hex = SHA256.hash(data: data).map {
                String(format: "%02x", $0)
            }.joined()
        }
        try verifyDigest(hex: hex, descriptor: descriptor, label: label)
    }

    private static func verifyDigest(
        hex: String, descriptor: RegistryDescriptor, label: String
    ) throws {
        guard descriptor.digest.hasSuffix(":\(hex)") else {
            throw PullError.corrupt(
                "the \(label) digest does not match the manifest "
                    + "(\(descriptor.digest)); the download was damaged "
                    + "or substituted."
            )
        }
    }
}

// MARK: - Registry wire types

private struct RegistryManifest: Decodable {
    var mediaType: String?
    var manifests: [RegistryIndexEntry]?
    var config: RegistryDescriptor?
    var layers: [RegistryDescriptor]?
}

private struct RegistryIndexEntry: Decodable {
    var mediaType: String?
    var digest: String
    var size: Int64
    var platform: RegistryPlatform?
    var annotations: [String: String]?
}

private struct RegistryPlatform: Decodable {
    var architecture: String?
    var os: String?
    var variant: String?
}

private struct RegistryDescriptor: Decodable {
    var mediaType: String?
    var digest: String
    var size: Int64
}

// MARK: - Registry client

/// Anonymous Registry HTTP API v2 client for one repository. A 401
/// Bearer challenge is answered by fetching a token from the realm it
/// names (Docker Hub, GHCR, Quay and friends all issue anonymous pull
/// tokens this way); a registry that still refuses is reported as
/// needing a login, which Kernarium does not collect.
private final class RegistryClient: @unchecked Sendable {
    private let reference: DockerPull.ImageReference
    private let downloadDelegate: DownloadDelegate
    private let session: URLSession
    private let tokenLock = NSLock()
    private var tokens: [String: String] = [:]
    /// The most recent token, attached preemptively so each blob does
    /// not spend a 401 round trip; refreshed if the registry refuses it.
    private var lastToken: String?

    init(reference: DockerPull.ImageReference) {
        self.reference = reference
        let delegate = DownloadDelegate()
        downloadDelegate = delegate
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        // A multi-gigabyte layer on a slow link is legitimate.
        configuration.timeoutIntervalForResource = 4 * 60 * 60
        configuration.httpAdditionalHeaders = [
            "User-Agent": "Kernarium (iOS; anonymous docker pull)"
        ]
        session = URLSession(
            configuration: configuration,
            delegate: delegate,
            delegateQueue: nil
        )
    }

    private func currentToken() -> String? {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        return lastToken
    }

    func finish() {
        session.invalidateAndCancel()
    }

    func manifest(reference manifestReference: String) async throws -> Data {
        var request = URLRequest(
            url: try endpoint(
                "manifests/\(manifestReference)"
            )
        )
        request.setValue(
            [
                "application/vnd.oci.image.index.v1+json",
                "application/vnd.docker.distribution.manifest.list.v2+json",
                "application/vnd.oci.image.manifest.v1+json",
                "application/vnd.docker.distribution.manifest.v2+json",
            ].joined(separator: ", "),
            forHTTPHeaderField: "Accept"
        )
        let (data, response) = try await authorizedData(request)
        guard (200..<300).contains(response.statusCode) else {
            throw httpError(
                status: response.statusCode, body: data,
                what: "manifest for \(reference.repoTag)"
            )
        }
        return data
    }

    func downloadBlob(
        digest: String,
        to destination: URL,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        let url = try endpoint("blobs/\(digest)")
        var token = currentToken()
        for attempt in 0..<2 {
            var request = URLRequest(url: url)
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            if let token {
                request.setValue(
                    "Bearer \(token)", forHTTPHeaderField: "Authorization"
                )
            }
            let response: HTTPURLResponse
            do {
                response = try await downloadDelegate.download(
                    session: session, request: request, to: destination,
                    progress: progress
                )
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch let error as URLError {
                throw DockerPull.PullError.network(
                    error.localizedDescription
                )
            }
            if (200..<300).contains(response.statusCode) {
                return
            }
            let body = errorBody(at: destination)
            try? FileManager.default.removeItem(at: destination)
            if response.statusCode == 401, attempt == 0,
                let challenge = bearerChallenge(response)
            {
                token = try await fetchToken(
                    challenge: challenge, forceRefresh: token != nil
                )
                continue
            }
            throw httpError(
                status: response.statusCode, body: body,
                what: "blob \(digest)"
            )
        }
    }

    /// `https://<host>/v2/<repository>/<suffix>`; plain HTTP only for a
    /// local registry, which App Transport Security otherwise refuses
    /// anyway. Repository and digest are already charset-validated, so
    /// the composed string is a well-formed URL.
    private func endpoint(_ suffix: String) throws -> URL {
        let host = reference.registryHost
        let local = host == "localhost" || host.hasPrefix("localhost:")
            || host.hasPrefix("127.0.0.1")
        let scheme = local ? "http" : "https"
        guard
            let url = URL(
                string: "\(scheme)://\(host)/v2/\(reference.repository)/\(suffix)"
            )
        else {
            throw DockerPull.PullError.invalidReference(
                "cannot form a registry URL for \(reference.repoTag)."
            )
        }
        return url
    }

    private func authorizedData(
        _ request: URLRequest
    ) async throws -> (Data, HTTPURLResponse) {
        var request = request
        var carriedToken = currentToken()
        if let carriedToken {
            request.setValue(
                "Bearer \(carriedToken)", forHTTPHeaderField: "Authorization"
            )
        }
        for attempt in 0..<2 {
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch let error as URLError {
                throw DockerPull.PullError.network(
                    error.localizedDescription
                )
            }
            guard let http = response as? HTTPURLResponse else {
                throw DockerPull.PullError.network(
                    "the registry did not answer with HTTP."
                )
            }
            guard http.statusCode == 401, attempt == 0,
                let challenge = bearerChallenge(http)
            else {
                return (data, http)
            }
            let token = try await fetchToken(
                challenge: challenge, forceRefresh: carriedToken != nil
            )
            carriedToken = token
            request.setValue(
                "Bearer \(token)", forHTTPHeaderField: "Authorization"
            )
        }
        throw DockerPull.PullError.registry(
            "the registry kept refusing the request."
        )
    }

    private struct BearerChallenge {
        var realm: String
        var service: String?
        var scope: String?
    }

    private func bearerChallenge(
        _ response: HTTPURLResponse
    ) -> BearerChallenge? {
        guard
            let header = response.value(forHTTPHeaderField: "WWW-Authenticate")
        else { return nil }
        // `Bearer realm="…",service="…",scope="repository:…:pull"`;
        // values may contain commas, so split outside quotes only.
        var rest = header.trimmingCharacters(in: .whitespaces)
        guard rest.lowercased().hasPrefix("bearer") else { return nil }
        rest = String(rest.dropFirst("bearer".count))
        var parameters: [String: String] = [:]
        var part = ""
        var inQuotes = false
        var parts: [String] = []
        for character in rest {
            if character == "\"" { inQuotes.toggle() }
            if character == ",", !inQuotes {
                parts.append(part)
                part = ""
            } else {
                part.append(character)
            }
        }
        parts.append(part)
        for part in parts {
            guard let equals = part.firstIndex(of: "=") else { continue }
            let key = part[..<equals]
                .trimmingCharacters(in: .whitespaces).lowercased()
            var value = part[part.index(after: equals)...]
                .trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            parameters[key] = value
        }
        guard let realm = parameters["realm"], !realm.isEmpty else {
            return nil
        }
        return BearerChallenge(
            realm: realm,
            service: parameters["service"],
            scope: parameters["scope"]
                ?? "repository:\(reference.repository):pull"
        )
    }

    private func fetchToken(
        challenge: BearerChallenge,
        forceRefresh: Bool = false
    ) async throws -> String {
        let cacheKey = [
            challenge.realm, challenge.service ?? "", challenge.scope ?? "",
        ].joined(separator: "|")
        if !forceRefresh {
            tokenLock.lock()
            let cached = tokens[cacheKey]
            tokenLock.unlock()
            if let cached { return cached }
        }

        guard var components = URLComponents(string: challenge.realm) else {
            throw DockerPull.PullError.corrupt(
                "the registry named an invalid token realm."
            )
        }
        var query = (components.queryItems ?? []).filter {
            $0.name != "service" && $0.name != "scope"
        }
        if let service = challenge.service {
            query.append(URLQueryItem(name: "service", value: service))
        }
        if let scope = challenge.scope {
            query.append(URLQueryItem(name: "scope", value: scope))
        }
        components.queryItems = query
        guard let url = components.url else {
            throw DockerPull.PullError.corrupt(
                "the registry named an invalid token realm."
            )
        }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            throw DockerPull.PullError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse,
            (200..<300).contains(http.statusCode)
        else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw DockerPull.PullError.registry(
                "the registry would not issue an anonymous pull token "
                    + "(HTTP \(status)). The image is probably private; "
                    + "Kernarium pulls anonymously and does not collect "
                    + "registry logins."
            )
        }
        guard
            let object = try? JSONSerialization.jsonObject(with: data),
            let json = object as? [String: Any],
            let token = (json["token"] as? String)
                ?? (json["access_token"] as? String),
            !token.isEmpty
        else {
            throw DockerPull.PullError.corrupt(
                "the token response carried no token."
            )
        }
        tokenLock.lock()
        tokens[cacheKey] = token
        lastToken = token
        tokenLock.unlock()
        return token
    }

    /// A registry error body, when it is small enough to be one.
    private func errorBody(at url: URL) -> Data {
        let attributes = try? FileManager.default.attributesOfItem(
            atPath: url.path
        )
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        guard size <= 1 << 20 else { return Data() }
        return (try? Data(contentsOf: url)) ?? Data()
    }

    private func httpError(
        status: Int, body: Data, what: String
    ) -> DockerPull.PullError {
        var detail = ""
        if let object = try? JSONSerialization.jsonObject(with: body),
            let json = object as? [String: Any],
            let errors = json["errors"] as? [[String: Any]],
            let message = errors.first?["message"] as? String
        {
            detail = " (\(message))"
        }
        switch status {
        case 401, 403:
            return .registry(
                "The registry requires authentication for "
                    + "\(reference.repoTag) (HTTP \(status))\(detail). "
                    + "Kernarium pulls anonymously, so private images "
                    + "cannot be pulled."
            )
        case 404:
            return .registry(
                "\(reference.repoTag) was not found on "
                    + "\(reference.registryHost) (HTTP 404)\(detail). "
                    + "Check the image name and tag."
            )
        case 429:
            return .registry(
                "The registry is rate-limiting anonymous pulls "
                    + "(HTTP 429)\(detail). Wait a while and try again."
            )
        default:
            return .registry(
                "The registry answered HTTP \(status) for the \(what)"
                    + "\(detail)."
            )
        }
    }
}

/// One download at a time, bridged to async/await. The finished file is
/// moved out of the system's temp location inside the delegate callback,
/// the only moment it is guaranteed to exist.
private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var continuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var destination: URL?
    private var response: HTTPURLResponse?
    private var task: URLSessionDownloadTask?
    private var progressHandler: (@Sendable (Int64, Int64) -> Void)?
    private var lastProgress = Date.distantPast

    func download(
        session: URLSession,
        request: URLRequest,
        to destination: URL,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> HTTPURLResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.downloadTask(with: request)
                lock.lock()
                self.continuation = continuation
                self.destination = destination
                self.response = nil
                self.task = task
                self.progressHandler = progress
                self.lastProgress = .distantPast
                lock.unlock()
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            lock.lock()
            let task = self.task
            lock.unlock()
            task?.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        lock.lock()
        let handler = progressHandler
        let now = Date()
        let due = now.timeIntervalSince(lastProgress) >= 0.1
            || totalBytesWritten == totalBytesExpectedToWrite
        if due { lastProgress = now }
        lock.unlock()
        if due {
            handler?(totalBytesWritten, totalBytesExpectedToWrite)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        lock.lock()
        let destination = self.destination
        response = downloadTask.response as? HTTPURLResponse
        lock.unlock()
        guard let destination else { return }
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            // Recorded by leaving no file; didCompleteWithError resumes
            // and the caller's size check reports the shortfall. Keep
            // the response so an HTTP error still maps correctly.
            try? Data().write(to: destination)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        lock.lock()
        let continuation = self.continuation
        let response = self.response ?? task.response as? HTTPURLResponse
        self.continuation = nil
        self.destination = nil
        self.response = nil
        self.task = nil
        self.progressHandler = nil
        lock.unlock()
        guard let continuation else { return }
        if let error {
            continuation.resume(throwing: error)
        } else if let response {
            continuation.resume(returning: response)
        } else {
            continuation.resume(
                throwing: DockerPull.PullError.network(
                    "the download finished without a response."
                )
            )
        }
    }
}

// MARK: - Streaming tar writer

/// Minimal ustar writer for the assembled archive: short ASCII names,
/// octal fields with base-256 size for layers over 8 GiB, file contents
/// copied (and hashed) in chunks.
private final class TarWriter {
    private let handle: FileHandle
    private let modificationTime = Int(Date().timeIntervalSince1970)

    init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }

    func appendDirectory(_ name: String) throws {
        try writeHeader(name: name + "/", size: 0, typeFlag: 0x35, mode: 0o755)
    }

    func appendData(_ data: Data, name: String) throws {
        try writeHeader(
            name: name, size: UInt64(data.count), typeFlag: 0x30, mode: 0o644
        )
        try handle.write(contentsOf: data)
        try writePadding(for: UInt64(data.count))
    }

    /// Copies a file into the archive, returning the hex digest of its
    /// contents under `digestAlgorithm` (`sha256` or `sha512`).
    func appendFile(
        at url: URL,
        name: String,
        size: UInt64,
        digestAlgorithm: String,
        progress: (Int64) -> Void
    ) throws -> String {
        if digestAlgorithm == "sha512" {
            return try appendFile(
                at: url, name: name, size: size,
                hasher: SHA512(), progress: progress
            )
        }
        return try appendFile(
            at: url, name: name, size: size,
            hasher: SHA256(), progress: progress
        )
    }

    private func appendFile<Hasher: HashFunction>(
        at url: URL,
        name: String,
        size: UInt64,
        hasher: Hasher,
        progress: (Int64) -> Void
    ) throws -> String {
        try writeHeader(name: name, size: size, typeFlag: 0x30, mode: 0o644)
        let source = try FileHandle(forReadingFrom: url)
        defer { try? source.close() }
        var hasher = hasher
        var copied: UInt64 = 0
        while let chunk = try source.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: chunk)
            try handle.write(contentsOf: chunk)
            copied += UInt64(chunk.count)
            progress(Int64(clamping: copied))
        }
        guard copied == size else {
            throw DockerPull.PullError.corrupt(
                "\(name) changed size while the archive was assembled."
            )
        }
        try writePadding(for: size)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func finish() throws {
        // Two zero blocks end the archive; a full 10 KiB block keeps
        // strict tar readers happy.
        try handle.write(contentsOf: Data(count: 10240))
        try handle.synchronize()
        try handle.close()
    }

    private func writePadding(for size: UInt64) throws {
        let padding = (512 - size % 512) % 512
        if padding > 0 {
            try handle.write(contentsOf: Data(count: Int(padding)))
        }
    }

    private func writeHeader(
        name: String, size: UInt64, typeFlag: UInt8, mode: Int
    ) throws {
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ string: String, at offset: Int, length: Int) {
            for (index, byte) in string.utf8.prefix(length).enumerated() {
                header[offset + index] = byte
            }
        }
        func putOctal(_ value: UInt64, at offset: Int, length: Int) {
            // Zero-padded octal, NUL-terminated, filling the field.
            var text = String(value, radix: 8)
            while text.count < length - 1 { text = "0" + text }
            put(text, at: offset, length: length - 1)
        }
        put(name, at: 0, length: 100)
        putOctal(UInt64(mode), at: 100, length: 8)
        putOctal(0, at: 108, length: 8)  // uid
        putOctal(0, at: 116, length: 8)  // gid
        if size < 0o100000000000 {
            putOctal(size, at: 124, length: 12)
        } else {
            // Base-256: high bit set, big-endian magnitude.
            header[124] = 0x80
            var remaining = size
            for index in stride(from: 135, through: 125, by: -1) {
                header[index] = UInt8(remaining & 0xff)
                remaining >>= 8
            }
        }
        putOctal(UInt64(max(modificationTime, 0)), at: 136, length: 12)
        header[156] = typeFlag
        put("ustar", at: 257, length: 6)
        put("00", at: 263, length: 2)
        putOctal(0, at: 329, length: 8)  // devmajor
        putOctal(0, at: 337, length: 8)  // devminor
        for index in 148..<156 { header[index] = 0x20 }
        let checksum = header.reduce(0) { $0 + Int($1) }
        var checksumText = String(checksum, radix: 8)
        while checksumText.count < 6 { checksumText = "0" + checksumText }
        put(checksumText, at: 148, length: 6)
        header[154] = 0
        header[155] = 0x20
        try handle.write(contentsOf: Data(header))
    }
}

// MARK: - View

/// Paste-a-command pull control, embeddable in a form or list section.
/// On success `onPulled` receives the guest filename in Documents; the
/// embedding view decides whether that also selects or activates it.
struct DockerPullView: View {
    private let documents: URL
    private let onPulled: (String) -> Void

    @State private var command = ""
    @State private var progress: Double?
    @State private var stage = ""
    @State private var errorMessage: String?
    @State private var successMessage: String?
    @State private var pullTask: Task<Void, Never>?

    init(
        documents: URL = RootfsImage.documentsDirectory,
        onPulled: @escaping (String) -> Void
    ) {
        self.documents = documents
        self.onPulled = onPulled
    }

    private var isPulling: Bool { progress != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("docker pull alpine:latest", text: $command)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .submitLabel(.go)
                    .disabled(isPulling)
                    .onSubmit { startPull() }
                    .accessibilityIdentifier("dockerPullTextField")
                if isPulling {
                    Button("Cancel", role: .cancel) {
                        pullTask?.cancel()
                    }
                    .accessibilityIdentifier("dockerPullCancelButton")
                } else {
                    Button("Pull") { startPull() }
                        .buttonStyle(.borderedProminent)
                        .disabled(
                            command.trimmingCharacters(
                                in: .whitespacesAndNewlines
                            ).isEmpty
                        )
                        .accessibilityIdentifier("dockerPullButton")
                }
            }
            if let progress {
                ProgressView(value: progress)
                    .accessibilityIdentifier("dockerPullProgress")
                Text(stage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let successMessage {
                Text(successMessage)
                    .font(.footnote)
                    .foregroundStyle(.green)
                    .accessibilityIdentifier("dockerPullSuccess")
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("dockerPullError")
            }
            Text(
                "Pulls a public linux/arm64 image anonymously from its "
                    + "registry and stores it as a .docker.tar guest. "
                    + "Private images need a login and cannot be pulled."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        // No onDisappear cancel: in a List/Form the row disappears when
        // scrolled off, which must not kill a pull. The Cancel button
        // is the stop; a pull whose view was dismissed still lands the
        // guest in Documents.
    }

    private func startPull() {
        let input = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !isPulling else { return }
        errorMessage = nil
        successMessage = nil
        progress = 0
        stage = "Starting…"
        let documents = documents
        pullTask = Task { @MainActor in
            do {
                let filename = try await DockerPull.pull(
                    command: input, documents: documents
                ) { fraction, stageText in
                    Task { @MainActor in
                        progress = fraction
                        stage = stageText
                    }
                }
                progress = nil
                stage = ""
                successMessage = "Pulled \(filename)."
                onPulled(filename)
            } catch is CancellationError {
                progress = nil
                stage = ""
                errorMessage = "Pull cancelled."
            } catch {
                progress = nil
                stage = ""
                errorMessage = error.localizedDescription
            }
            pullTask = nil
        }
    }
}
