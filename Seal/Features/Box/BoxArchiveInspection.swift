import Foundation
import ZIPFoundation

enum BoxArchiveInspection {
    struct Executable: Codable, Sendable {
        let minimumOS: String
        let architectures: [String]
        let libraries: [String]
        let hasSignature: Bool
    }

    static func inspect(_ source: URL, in staging: URL, supportedOS: OperatingSystemVersion) throws -> Executable {
        let archive = try Archive(url: source, accessMode: .read)
        guard (1...50_000).contains(archive.entryCount) else { throw invalidArchive }
        let encoding = IPAArchivePathPolicy.selectEncoding(
            utf8Archive: archive, defaultArchive: archive, maximumMetadataSize: ArchiveLimits().maximumMetadataSize
        )
        let files = try validateLayout(archive, encoding: encoding)
        let manifests = files.keys.filter(IPAArchivePathPolicy.isMainInfoPlist)
        guard manifests.count == 1, let manifestPath = manifests.first, let manifest = files[manifestPath],
              manifest.uncompressedSize <= ArchiveLimits().maximumMetadataSize else { throw invalidArchive }
        let manifestData = try validatedData(manifest, in: archive)
        guard let info = try PropertyListSerialization.propertyList(from: manifestData, format: nil) as? [String: Any],
              let name = info["CFBundleExecutable"] as? String,
              ArchivePathValidator.isSafe(name), !name.contains("/") else { throw invalidArchive }
        let executablePath = String(manifestPath.dropLast("Info.plist".count)) + name
        guard let executable = files[executablePath] else { throw invalidArchive }
        let available = try staging.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        if let available, UInt64(max(0, available)) < executable.uncompressedSize {
            throw failure("储存空间不足，无法检查 IPA 主程序。", code: "SEAL-BOX-005")
        }
        let output = staging.appendingPathComponent("Executable", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: output) }
        guard FileManager.default.createFile(atPath: output.path, contents: nil) else { throw invalidArchive }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        for entry in files.values {
            try Task.checkCancellation()
            try validate(entry, in: archive, writingTo: entry.path == executable.path ? handle : nil)
        }

        let slices = try IPAPluginMachO.read(output, ignoringLegacyArchitectures: true)
            .filter(IPAPluginMachO.isDeviceIOS)
        let arm64 = slices.filter { ["arm64", "arm64e"].contains(IPAPluginMachO.architectureName($0)) }
        guard !arm64.isEmpty else {
            throw failure("IPA 没有兼容的 iOS arm64 主程序。", code: "SEAL-BOX-002")
        }
        for slice in arm64 {
            for command in slice.commands {
                let kind = word(command, at: 0)
                if (kind == 0x21 || kind == 0x2c), word(command, at: 16) != 0 {
                    throw failure("此 IPA 的主程序受加密保护。", code: "SEAL-BOX-003")
                }
            }
        }
        let executableSlices = try IPAPluginMachO.read(output, fileType: 2, ignoringLegacyArchitectures: true)
            .filter(IPAPluginMachO.isDeviceIOS)
        let packagedMinimum = info["MinimumOSVersion"] as? String
        let version = try minimumVersion(declared: packagedMinimum, slices: arm64, supportedOS: supportedOS)
        let libraries = executableSlices.flatMap { $0.commands.compactMap(IPAPluginMachO.libraryPath) }
        return Executable(
            minimumOS: version, architectures: Set(arm64.map(IPAPluginMachO.architectureName)).sorted(),
            libraries: Array(Set(libraries)).sorted(),
            hasSignature: arm64.allSatisfy { $0.commands.contains { word($0, at: 0) == 0x1d } }
        )
    }

    static let maximumExpandedSize: UInt64 = 8 * 1_024 * 1_024 * 1_024

    static func validateLayout(_ archive: Archive, encoding: IPAArchivePathEncoding) throws -> [String: Entry] {
        guard (1...50_000).contains(archive.entryCount) else { throw invalidArchive }
        var entries: [String: Entry] = [:]
        var declaredPaths = Set<String>()
        var directories: [String: String] = [:]
        var occupiedFiles = Set<String>()
        var expanded: UInt64 = 0
        for (index, entry) in archive.enumerated() {
            try Task.checkCancellation()
            let path = encoding.path(for: entry)
            let pathWithoutTrailingSlash = entry.type == .directory && path.hasSuffix("/") ? String(path.dropLast()) : path
            guard index < 50_000, path.utf8.count <= 1_024, !path.contains("//"),
                  ArchivePathValidator.isSafe(pathWithoutTrailingSlash),
                  entry.type == .file || entry.type == .directory,
                  expanded <= maximumExpandedSize,
                  entry.uncompressedSize <= maximumExpandedSize - expanded,
                  entry.uncompressedSize / max(1, entry.compressedSize) <= 1_100 else { throw invalidArchive }
            let key = pathKey(pathWithoutTrailingSlash)
            guard declaredPaths.insert(key).inserted else { throw invalidArchive }
            let parts = pathWithoutTrailingSlash.split(separator: "/")
            let directoryCount = entry.type == .directory ? parts.count : parts.count - 1
            var ancestor = ""
            for component in parts.prefix(directoryCount) {
                ancestor = ancestor.isEmpty ? String(component) : ancestor + "/" + component
                let ancestorKey = pathKey(ancestor)
                guard !occupiedFiles.contains(ancestorKey),
                      directories[ancestorKey].map({ $0.utf8.elementsEqual(ancestor.utf8) }) ?? true else {
                    throw invalidArchive
                }
                directories[ancestorKey] = ancestor
            }
            if entry.type == .file {
                guard directories[key] == nil, occupiedFiles.insert(key).inserted else { throw invalidArchive }
                entries[path] = entry
            } else {
                guard entry.uncompressedSize == 0 else { throw invalidArchive }
            }
            expanded += entry.uncompressedSize
        }
        guard UInt64(declaredPaths.count) == archive.entryCount else { throw invalidArchive }
        return entries
    }

    private static func pathKey(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    static func validatedData(_ entry: Entry, in archive: Archive) throws -> Data {
        var data = Data()
        let crc = try archive.extract(entry) { chunk in
            guard UInt64(chunk.count) <= entry.uncompressedSize - UInt64(data.count) else { throw invalidArchive }
            data.append(chunk)
        }
        guard crc == entry.checksum, UInt64(data.count) == entry.uncompressedSize else { throw invalidArchive }
        return data
    }

    static func validate(_ entry: Entry, in archive: Archive, writingTo output: FileHandle?) throws {
        var remaining = entry.uncompressedSize
        let crc = try archive.extract(entry) { data in
            try Task.checkCancellation()
            guard UInt64(data.count) <= remaining else { throw invalidArchive }
            remaining -= UInt64(data.count)
            try output?.write(contentsOf: data)
        }
        guard crc == entry.checksum, remaining == 0 else { throw invalidArchive }
    }

    private static func minimumVersion(
        declared: String?, slices: [IPAPluginMachO.Slice], supportedOS: OperatingSystemVersion
    ) throws -> String {
        var versions: [[Int]] = []
        if let declared {
            let parts = declared.split(separator: ".", omittingEmptySubsequences: false)
            let numbers = parts.compactMap { Int($0) }
            guard (1...3).contains(parts.count), numbers.count == parts.count,
                  numbers.allSatisfy({ $0 >= 0 }) else { throw invalidArchive }
            versions.append(numbers + Array(repeating: 0, count: 3 - numbers.count))
        }
        for command in slices.flatMap(\.commands) {
            let id = word(command, at: 0)
            let raw: UInt32
            switch id {
            case 0x32: raw = word(command, at: 12)
            case 0x25: raw = word(command, at: 8)
            default: continue
            }
            versions.append([Int(raw >> 16), Int((raw >> 8) & 255), Int(raw & 255)])
        }
        guard let minimum = versions.max(by: { $0.lexicographicallyPrecedes($1) }) else { throw invalidArchive }
        let current = [supportedOS.majorVersion, supportedOS.minorVersion, supportedOS.patchVersion]
        let label = minimum.map(String.init).joined(separator: ".")
        guard !current.lexicographicallyPrecedes(minimum) else {
            throw failure("此 IPA 至少需要 iOS \(label)。", code: "SEAL-BOX-004")
        }
        return label
    }

    private static func word(_ bytes: Data, at offset: Int) -> UInt32 {
        guard bytes.count >= offset + 4 else { return 0 }
        return bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }.littleEndian
    }

    private static var invalidArchive: ImportFailure {
        failure("IPA 已损坏，或包含不安全、重复或超出限制的归档内容。", code: "SEAL-BOX-001")
    }

    private static func failure(_ reason: String, code: String) -> ImportFailure {
        ImportFailure(title: "无法导入 Box", reason: reason, recovery: "选择其他 IPA", code: code)
    }
}
