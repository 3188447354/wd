import Foundation
import Testing
@testable import Seal

@MainActor
struct SealIncomingURLQueueTests {
    @Test func coldAndWarmDeliveryCoalesceUntilFinished() {
        let queue = SealIncomingURLQueue()
        let file = URL.temporaryDirectory.appending(path: "Example.ipa")
        var events = 0
        queue.onFileReceived = { events += 1 }
        queue.enqueue(file)
        queue.enqueue(file)
        #expect(queue.requests.count == 1)
        let request = queue.take(at: 0)
        queue.enqueue(file)
        #expect(queue.requests.isEmpty)
        queue.finish(request, accepted: false)
        queue.enqueue(file)
        #expect(events == 2)
        #expect(queue.requests.first?.id != request.id)
    }

    @Test func separateFilesAndDeepLinksSurvive() throws {
        let queue = SealIncomingURLQueue()
        let first = URL.temporaryDirectory.appending(path: "A/Test.ipa")
        let second = URL.temporaryDirectory.appending(path: "B/Test.ipa")
        let link = try #require(URL(string: "seal://example"))
        for url in [first, second, link] { queue.enqueue(url) }
        #expect(queue.take(at: 2).url == link)
        #expect(queue.requests.map(\.url) == [first, second])
    }

    @Test func onlyAcceptedInboxCopiesAreRemoved() async throws {
        let files = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let inbox = root.appending(path: "Inbox", directoryHint: .isDirectory)
        try files.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let file = inbox.appending(path: "Test.IPA")
        let external = root.appending(path: "Test.IPA")
        for url in [file, external, inbox.appending(path: "note.txt")] { try Data([1]).write(to: url) }
        let queue = SealIncomingURLQueue(inbox: inbox)
        queue.recoverInbox()
        for _ in 0..<100 where queue.requests.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try #require(queue.requests.count == 1)
        #expect(queue.requests.first?.url.lastPathComponent == "Test.IPA")
        queue.finish(queue.take(at: 0), accepted: false)
        #expect(files.fileExists(atPath: file.path))
        for url in [file, external] {
            queue.enqueue(url)
            queue.finish(queue.take(at: 0), accepted: true)
        }
        #expect(!files.fileExists(atPath: file.path))
        #expect(files.fileExists(atPath: external.path))
    }
}
