import Combine
import Foundation

/// Retains access from the scene callback through foreground and onboarding transitions.
final class SealIncomingURL: Identifiable {
    let id = UUID()
    let url: URL
    let key: URL
    private let hasSecurityScope: Bool

    init(_ url: URL) {
        self.url = url
        self.key = Self.identity(url)
        hasSecurityScope = url.isFileURL && url.startAccessingSecurityScopedResource()
    }

    static func identity(_ url: URL) -> URL {
        guard url.isFileURL else { return url }
        // UIKit and the Inbox scan can supply different URL metadata for one file.
        return URL(fileURLWithPath: url.standardizedFileURL.path, isDirectory: false)
    }

    deinit {
        if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
    }
}

@MainActor
final class SealIncomingURLQueue: ObservableObject {
    static let shared = SealIncomingURLQueue()
    @Published private(set) var requests: [SealIncomingURL] = []
    private var importing = Set<URL>()
    private var recoveringInbox = false
    private var completedDuringScan = Set<URL>()
    var onFileReceived: (() -> Void)?
    private let inbox: URL

    init(inbox: URL = URL.documentsDirectory.appending(path: "Inbox", directoryHint: .isDirectory)) {
        self.inbox = inbox
    }

    func enqueue(_ url: URL) {
        let key = SealIncomingURL.identity(url)
        guard !importing.contains(key),
              !requests.contains(where: { $0.key == key }) else { return }
        requests.append(SealIncomingURL(url))
        if url.isFileURL { onFileReceived?() }
    }

    func take(at index: Int) -> SealIncomingURL {
        let request = requests.remove(at: index)
        if request.url.isFileURL { importing.insert(request.key) }
        return request
    }

    func finish(_ request: SealIncomingURL, accepted: Bool) {
        importing.remove(request.key)
        guard accepted, request.url.isFileURL,
              request.url.deletingLastPathComponent().resolvingSymlinksInPath().path == inbox.resolvingSymlinksInPath().path
        else { return }
        if recoveringInbox { completedDuringScan.insert(request.key) }
        // Delete only the Inbox entry, never the target of a symlink.
        try? FileManager.default.removeItem(at: request.url)
    }

    func recoverInbox() {
        guard !recoveringInbox else { return }
        recoveringInbox = true
        Task {
            defer { recoveringInbox = false; completedDuringScan.removeAll() }
            let inbox = self.inbox
            let files = await Task.detached(priority: .utility) {
                return ((try? FileManager.default.contentsOfDirectory(
                    at: inbox, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )) ?? []).filter { url in
                    guard ["ipa", "zip"].contains(url.pathExtension.lowercased()),
                          let flags = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    else { return false }
                    return flags.isRegularFile == true && flags.isSymbolicLink != true
                }
            }.value
            for file in files where !completedDuringScan.contains(SealIncomingURL.identity(file)) { enqueue(file) }
        }
    }
}
