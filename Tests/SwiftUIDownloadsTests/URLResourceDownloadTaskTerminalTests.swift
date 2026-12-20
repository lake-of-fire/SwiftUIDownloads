import Combine
import XCTest
@testable import SwiftUIDownloads

private final class ImmediatePayloadURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["ETag": "terminal-test"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("payload".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class URLResourceDownloadTaskTerminalTests: XCTestCase {
    func testExistingDestinationReplacementFailurePublishesExactlyOneFailureTerminalResult() throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "swiftui-download-terminal-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: tempDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let installDirectory = tempDirectory.appendingPathComponent(
            "install",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: installDirectory,
            withIntermediateDirectories: true
        )
        let destination = installDirectory.appendingPathComponent("payload.bin")
        let originalPayload = Data("existing-payload".utf8)
        try originalPayload.write(to: destination)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555],
            ofItemAtPath: installDirectory.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: installDirectory.path
            )
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImmediatePayloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let task = URLResourceDownloadTask(
            session: session,
            url: URL(string: "https://swiftui-downloads-terminal.test/payload")!,
            destination: destination,
            operationKey: DownloadOperationKey(
                sourceURL: URL(string: "https://swiftui-downloads-terminal.test/payload")!,
                destinationURL: destination
            )
        )
        let completion = expectation(description: "terminal completion")
        var terminalResults: [Error?] = []
        var publisherCompletion: Subscribers.Completion<Error>?
        let cancellable = task.publisher.sink(
            receiveCompletion: { result in
                publisherCompletion = result
                completion.fulfill()
            },
            receiveValue: { progress in
                guard case .completed(_, _, let error) = progress else { return }
                terminalResults.append(error)
            }
        )

        task.resume()
        wait(for: [completion], timeout: 2)
        withExtendedLifetime(cancellable) {}

        XCTAssertEqual(terminalResults.count, 1)
        XCTAssertTrue(terminalResults[0] is URLResourceDownloadInstallError)
        guard case .failure(let error) = publisherCompletion else {
            XCTFail("Expected one failure completion")
            return
        }
        XCTAssertTrue(error is URLResourceDownloadInstallError)
        XCTAssertEqual(
            try Data(contentsOf: destination),
            originalPayload,
            "A failed replacement must preserve the previously installed file"
        )
    }

    func testSubscriberTriggeredCompletionWaitsForCurrentProgressToReturn() {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://swiftui-downloads-terminal.test/reentrant")!
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let task = URLResourceDownloadTask(
            session: session, url: url, destination: destination,
            operationKey: DownloadOperationKey(sourceURL: url, destinationURL: destination)
        )
        var events = [String]()
        let subscription = task.publisher.sink(
            receiveCompletion: { _ in events.append("finished") },
            receiveValue: { value in
                switch value {
                case .downloading:
                    events.append("enter")
                    task.urlSession(session, task: task.downloadTask, didCompleteWithError: URLError(.cancelled))
                    events.append("leave")
                case .completed:
                    events.append("terminal")
                default:
                    break
                }
            }
        )
        withExtendedLifetime(subscription) {
            task.urlSession(session, downloadTask: task.downloadTask,
                            didWriteData: 1, totalBytesWritten: 1, totalBytesExpectedToWrite: 2)
        }
        XCTAssertEqual(events, ["enter", "leave", "terminal", "finished"])
    }

    func testConcurrentProgressCallbacksNeverEmitAfterTerminalCompletion() throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftui-download-concurrent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let destination = tempDirectory.appendingPathComponent("payload.bin")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImmediatePayloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        for iteration in 0..<25 {
            let url = URL(string: "https://swiftui-downloads-terminal.test/payload-\(iteration)")!
            let task = URLResourceDownloadTask(
                session: session,
                url: url,
                destination: destination,
                operationKey: DownloadOperationKey(sourceURL: url, destinationURL: destination)
            )
            let stateLock = NSLock()
            var sawCompleted = false
            var sawProgressAfterCompleted = false
            var concurrentSubscriberEntries = 0
            var activeSubscriberDepth = 0
            var completionCount = 0
            let done = expectation(description: "completion-\(iteration)")

            let cancellable = task.publisher.sink(
                receiveCompletion: { _ in
                    stateLock.lock()
                    activeSubscriberDepth += 1
                    if activeSubscriberDepth > 1 { concurrentSubscriberEntries += 1 }
                    completionCount += 1
                    activeSubscriberDepth -= 1
                    stateLock.unlock()
                    done.fulfill()
                },
                receiveValue: { value in
                    stateLock.lock()
                    activeSubscriberDepth += 1
                    if activeSubscriberDepth > 1 { concurrentSubscriberEntries += 1 }
                    switch value {
                    case .completed:
                        sawCompleted = true
                    case .downloading, .waitingForResponse, .uninitiated:
                        if sawCompleted { sawProgressAfterCompleted = true }
                    }
                    activeSubscriberDepth -= 1
                    stateLock.unlock()
                }
            )

            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                for step in 0..<20 {
                    task.urlSession(
                        session,
                        downloadTask: task.downloadTask,
                        didWriteData: 10,
                        totalBytesWritten: Int64((step + 1) * 10),
                        totalBytesExpectedToWrite: 200
                    )
                }
                group.leave()
            }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                task.cancel()
                group.leave()
            }
            task.resume()
            wait(for: [done], timeout: 3)
            XCTAssertEqual(group.wait(timeout: .now() + 3), .success)
            withExtendedLifetime(cancellable) {}

            XCTAssertEqual(completionCount, 1)
            XCTAssertEqual(concurrentSubscriberEntries, 0)
            XCTAssertFalse(sawProgressAfterCompleted)
        }
    }
}
