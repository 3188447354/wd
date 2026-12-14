import Foundation
import ZIPFoundation

/// 只映射主应用的固定路径，资源名、插件路径和原始 ZIP 字节保持原样。
struct IPAImportLayout: Equatable, Sendable {
    let payload: String
    let app: String
    let info: String
    let canonicalApp: String

    init?(infoPath: String) {
        guard infoPath.suffix(10).lowercased() == "info.plist" else { return nil }
        let parts = infoPath.split(separator: "/", omittingEmptySubsequences: false)
        guard (3...4).contains(parts.count), !parts[0].isEmpty,
              parts[parts.count - 3].lowercased() == "payload",
              parts.last?.lowercased() == "info.plist",
              ArchivePathValidator.isSafe(infoPath),
              !IPAArchivePathPolicy.isPackagingMetadata(infoPath) else { return nil }
        let name = parts[parts.count - 2]
        guard name.count > 4, name.lowercased().hasSuffix(".app") else { return nil }
        payload = parts.dropLast(2).joined(separator: "/")
        app = String(name)
        info = infoPath
        canonicalApp = String(name.dropLast(4)) + ".app"
    }

    var isStandard: Bool { info == "Payload/\(canonicalApp)/Info.plist" }

    func normalized(_ raw: String) -> String {
        if raw == info { return "Payload/\(canonicalApp)/Info.plist" }
        if raw == payload { return "Payload" }
        guard raw.hasPrefix(payload + "/") else { return raw }
        let relative = raw.dropFirst(payload.count + 1)
        if relative == app || relative.hasPrefix(app + "/") {
            return "Payload/" + canonicalApp + relative.dropFirst(app.count)
        }
        return "Payload/" + relative
    }

    // 不能将两个不同的源目录合并到同一个 Payload。重复普通资源仍交给原有签名解包策略。
    func hasConflictingRoot(_ raw: String) -> Bool {
        if raw == payload { return false }
        guard raw.hasPrefix(payload + "/") else {
            return raw.split(separator: "/", maxSplits: 1).first?.lowercased() == "payload"
        }
        let relative = raw.dropFirst(payload.count + 1)
        guard let directory = relative.split(separator: "/", maxSplits: 1).first else { return false }
        return directory != app && directory.lowercased() == canonicalApp.lowercased()
    }
}

struct IPAArchivePathEncoding: Equatable, Sendable {
    static let utf8 = Self(foundationEncoding: .utf8)
    static let archiveDefault = Self(foundationEncoding: nil)

    let foundationEncoding: String.Encoding?
    var layout: IPAImportLayout?

    func path(for entry: Entry) -> String {
        let raw = foundationEncoding.map { entry.path(using: $0) } ?? entry.path
        return layout?.normalized(raw) ?? raw
    }
}

enum IPAArchivePathPolicy {
    static func isPackagingMetadata(_ path: String) -> Bool {
        path.split(separator: "/").contains {
            $0 == "__MACOSX" || $0 == ".DS_Store" || $0.hasPrefix("._")
        }
    }

    static func isMainInfoPlist(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        return components.count == 3 && components[0] == "Payload"
            && components[1].lowercased().hasSuffix(".app") && components[2] == "Info.plist"
            && !isPackagingMetadata(path)
    }

    static func containsPayload(_ path: String) -> Bool {
        if path.hasPrefix("Payload/") { return true }
        let parts = path.split(separator: "/", maxSplits: 2)
        return parts.first?.lowercased() == "payload"
            || (parts.count >= 2 && parts[1].lowercased() == "payload"
                && !isPackagingMetadata(path))
    }

    static func canImportDownloadedIPA(in archive: Archive) throws -> Bool {
        var hasPayload = false
        var nestedCount = 0
        for (index, entry) in archive.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            let path = entry.path
            guard ArchivePathValidator.isSafe(path) else { return false }
            if !hasPayload && containsPayload(path) { hasPayload = true }
            if entry.type == .file, !isPackagingMetadata(path), path.lowercased().hasSuffix(".ipa") {
                nestedCount += 1
            }
        }
        if !hasPayload { return nestedCount == 1 }
        try Task.checkCancellation()
        let limit = ArchiveLimits().maximumMetadataSize
        return inspect(archive, using: .utf8, limit: limit)?.hasExecutable == true
            || inspect(archive, using: .archiveDefault, limit: limit)?.hasExecutable == true
    }

    static func selectEncoding(
        utf8Archive: Archive?,
        defaultArchive: Archive,
        maximumMetadataSize: UInt64
    ) -> IPAArchivePathEncoding {
        let utf8 = utf8Archive.flatMap { inspect($0, using: .utf8, limit: maximumMetadataSize) }
        if let utf8, utf8.hasExecutable { return utf8.encoding }
        let fallback = inspect(defaultArchive, using: .archiveDefault, limit: maximumMetadataSize)
        if let fallback, fallback.hasExecutable { return fallback.encoding }
        // 让解析器对缺失可执行文件、超大或损坏的 plist 给出原有的具体诊断。
        return utf8?.encoding ?? fallback?.encoding ?? .archiveDefault
    }

    private static func inspect(
        _ archive: Archive, using encoding: IPAArchivePathEncoding, limit: UInt64
    ) -> (encoding: IPAArchivePathEncoding, hasExecutable: Bool)? {
        var match: (Entry, IPAImportLayout)?
        for entry in archive where entry.type == .file {
            guard let layout = IPAImportLayout(infoPath: encoding.path(for: entry)) else { continue }
            guard match == nil else { return nil }
            match = (entry, layout)
        }
        guard let (entry, layout) = match else { return nil }
        var resolved = encoding
        if !layout.isStandard {
            for item in archive {
                let raw = encoding.path(for: item)
                guard ArchivePathValidator.isSafe(raw), !layout.hasConflictingRoot(raw) else { return nil }
            }
            resolved.layout = layout
        }
        let valid = entry.uncompressedSize <= limit && hasDeclaredMainExecutable(
            in: archive, infoEntry: entry, encoding: resolved, maximumMetadataSize: limit
        )
        return (resolved, valid)
    }

    private static func hasDeclaredMainExecutable(
        in archive: Archive,
        infoEntry: Entry,
        encoding: IPAArchivePathEncoding,
        maximumMetadataSize: UInt64
    ) -> Bool {
        var infoData = Data()
        do {
            _ = try archive.extract(infoEntry) { chunk in
                let currentSize = UInt64(infoData.count)
                guard currentSize <= maximumMetadataSize,
                      UInt64(chunk.count) <= maximumMetadataSize - currentSize else {
                    throw CocoaError(.fileReadTooLarge)
                }
                infoData.append(chunk)
            }
        } catch {
            return false
        }
        guard let info = try? PropertyListSerialization.propertyList(
            from: infoData,
            options: [],
            format: nil
        ) as? [String: Any],
        let executable = info["CFBundleExecutable"] as? String,
        executable.isEmpty == false,
        executable.contains("/") == false,
        executable.contains("\\") == false,
        executable.contains("\0") == false else { return false }

        let appRoot = encoding.path(for: infoEntry).split(separator: "/").dropLast().joined(separator: "/")
        let executablePath = "\(appRoot)/\(executable)"
        for entry in archive {
            if encoding.path(for: entry) == executablePath,
               entry.type == .file,
               entry.uncompressedSize > 0 {
                return true
            }
        }
        return false
    }
}
