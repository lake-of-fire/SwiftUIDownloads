import Combine
import Foundation
import XCTest
@testable import SwiftUIDownloads

private final class DeliveryScenarioURLProtocol: URLProtocol {
    static let signedEPUBURL = URL(string: "https://delivery.test/opaque.br?sig=a%2Fb+%2523")!
    static let epubBytes = Data("PK\u{03}\u{04}epub-payload".utf8)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        var headers = ["ETag": "delivery-v1", "Last-Modified": "Sun, 06 Nov 1994 08:49:37 GMT"]
        var status = 200
        var payload = Data("payload".utf8)
        switch url.lastPathComponent {
        case "partial":
            status = 206
            headers["Content-Range"] = "bytes 0-6/1000"
        case "mislabeled":
            headers["Content-Range"] = "bytes 0-6/1000"
        case "retry":
            status = 503
            headers["Retry-After"] = "7"
        case "opaque.br":
            guard url.absoluteString == Self.signedEPUBURL.absoluteString else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            headers["Content-Type"] = "application/epub+zip"
            payload = Self.epubBytes
        default: break
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Uses Apple URLSession download tasks and Combine, not the portable runner.
final class URLResourceDownloadDeliveryIntegrationTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let destination: URL
        let session: URLSession
        let task: URLResourceDownloadTask
    }

    private func fixture(_ scenario: String, existing: Bool = false) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("library/book.epub")
        if existing {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("previous-complete-book".utf8).write(to: destination)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeliveryScenarioURLProtocol.self]
        let session = URLSession(configuration: configuration)
        addTeardownBlock { session.invalidateAndCancel() }
        let url = URL(string: "https://delivery.test/" + scenario)!
        let task = URLResourceDownloadTask(session: session, url: url, destination: destination,
            operationKey: DownloadOperationKey(sourceURL: url, destinationURL: destination))
        return Fixture(root: root, destination: destination, session: session, task: task)
    }

    private func subscribe(_ task: URLResourceDownloadTask, recorder: DeliveryTerminalRecorder,
                           completion: XCTestExpectation) -> AnyCancellable {
        task.publisher.sink(receiveCompletion: { result in
            recorder.complete(result)
            completion.fulfill()
        }, receiveValue: { value in
            if case let .completed(destination, etag, error) = value {
                // The real controller reads these from inside its terminal subscriber.
                recorder.record(destination: destination, etag: etag, modifiedAt: task.responseLastModified,
                                responseURL: task.finalResponseURL, error: error)
            }
        })
    }

    @MainActor
    func testVerbatimTransferInstallsSignedBrotliSuffixAndRejectsConflictingReplay() async throws {
        let id = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let namespace = "DownloadTransferPolicyTests.\(id)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: namespace))
        let store = UserDefaultsDownloadableMetadataStore(
            userDefaults: defaults, metadataCacheNamespace: namespace
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeliveryScenarioURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            defaults.removePersistentDomain(forName: namespace)
            try? FileManager.default.removeItem(at: directory)
        }
        let url = DeliveryScenarioURLProtocol.signedEPUBURL
        let destination = directory.appendingPathComponent("opaque.br.epub")
        let download = Downloadable(
            url: url, name: "EPUB", localDestination: destination, metadataStore: store,
            transferPolicy: .verbatim
        )
        let controller = DownloadController(session: session)
        await controller.download(download)

        XCTAssertTrue(download.isFinishedProcessing, download.failureMessage ?? "")
        XCTAssertEqual(try Data(contentsOf: destination), DeliveryScenarioURLProtocol.epubBytes)
        XCTAssertEqual(download.validInstalledArtifactReceipt()?.requestedSourceURL.absoluteString, url.absoluteString)
        let remaining = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertFalse(remaining.contains(where: DownloadStagingPaths.isDownloadArtifact))

        let inferred = Downloadable(
            url: url, name: "Brotli", localDestination: destination, metadataStore: store
        )
        XCTAssertEqual(inferred.id, download.id)
        await controller.download(inferred)
        if case .completed(_, _, let error) = inferred.downloadProgress {
            XCTAssertTrue(error is DownloadOperationConfigurationConflictError)
        } else {
            XCTFail("Expected incompatible transfer policy to be rejected")
        }
        XCTAssertEqual(try Data(contentsOf: destination), DeliveryScenarioURLProtocol.epubBytes)
    }

    func testPartialHTTPDownloadCannotReplaceTheExistingFile() async throws {
        let fixture = try fixture("partial", existing: true), recorder = DeliveryTerminalRecorder()
        let done = expectation(description: "Partial response rejected")
        let subscription = subscribe(fixture.task, recorder: recorder, completion: done)
        fixture.task.resume()
        await fulfillment(of: [done], timeout: 5)
        withExtendedLifetime(subscription) {}
        XCTAssertEqual(recorder.results.count, 1)
        XCTAssertEqual((recorder.results.first?.error as? URLResourceDownloadHTTPError)?.statusCode, 206)
        XCTAssertTrue(recorder.failed)
        XCTAssertEqual(try String(contentsOf: fixture.destination, encoding: .utf8), "previous-complete-book")
    }

    func testMislabeledPartialResponseDoesNotCreateTheLibraryDirectory() async throws {
        let fixture = try fixture("mislabeled?sig=private%2Ftoken"), recorder = DeliveryTerminalRecorder()
        let done = expectation(description: "Range envelope rejected")
        let subscription = subscribe(fixture.task, recorder: recorder, completion: done)
        fixture.task.resume()
        await fulfillment(of: [done], timeout: 5)
        withExtendedLifetime(subscription) {}
        XCTAssertEqual(recorder.results.count, 1)
        let error = try XCTUnwrap(recorder.results.first?.error as? DownloadResponseAdmissionError)
        XCTAssertTrue(error.localizedDescription.contains("https://delivery.test/mislabeled"))
        XCTAssertFalse(error.localizedDescription.contains("private%2Ftoken"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.deletingLastPathComponent().path))
    }

    func testSuccessfulFileCallbackCannotBeReplayedToOverwriteItsDestination() async throws {
        let fixture = try fixture("complete"), recorder = DeliveryTerminalRecorder()
        let native = fixture.task.downloadTask
        let done = expectation(description: "Complete download")
        let subscription = subscribe(fixture.task, recorder: recorder, completion: done)
        fixture.task.resume()
        await fulfillment(of: [done], timeout: 5)
        let late = fixture.root.appendingPathComponent("late.part")
        try Data("must-not-replace-the-winner".utf8).write(to: late)
        fixture.task.urlSession(fixture.session, downloadTask: native, didFinishDownloadingTo: late)
        withExtendedLifetime(subscription) {}
        XCTAssertEqual(recorder.results.count, 1)
        XCTAssertFalse(recorder.failed)
        XCTAssertEqual(try String(contentsOf: fixture.destination, encoding: .utf8), "payload")
        XCTAssertEqual(try String(contentsOf: late, encoding: .utf8), "must-not-replace-the-winner")
        XCTAssertEqual(recorder.results.first?.etag, "delivery-v1")
        XCTAssertEqual(recorder.results.first?.modifiedAt, Date(timeIntervalSince1970: 784111777))
        XCTAssertEqual(recorder.results.first?.responseURL, URL(string: "https://delivery.test/complete"))
    }

    func testLateFileAfterFailureCannotCreateAFileOrPublishAgain() async throws {
        let fixture = try fixture("complete"), recorder = DeliveryTerminalRecorder()
        let native = fixture.task.downloadTask
        let done = expectation(description: "Failure terminal")
        let subscription = subscribe(fixture.task, recorder: recorder, completion: done)
        fixture.task.urlSession(fixture.session, task: native, didCompleteWithError: URLError(.timedOut))
        await fulfillment(of: [done], timeout: 5)
        let late = fixture.root.appendingPathComponent("late.part")
        try Data("late".utf8).write(to: late)
        fixture.task.urlSession(fixture.session, downloadTask: native, didFinishDownloadingTo: late)
        withExtendedLifetime(subscription) {}
        XCTAssertEqual(recorder.results.count, 1)
        XCTAssertEqual((recorder.results.first?.error as? URLError)?.code, .timedOut)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.deletingLastPathComponent().path))
        XCTAssertEqual(try String(contentsOf: late, encoding: .utf8), "late")
    }

    func testCancellationBeforeResumeStillDeliversOneObservableTerminal() async throws {
        let fixture = try fixture("complete", existing: true), recorder = DeliveryTerminalRecorder()
        fixture.task.cancel()
        let done = expectation(description: "Cancellation after subscription")
        let subscription = subscribe(fixture.task, recorder: recorder, completion: done)
        fixture.task.resume()
        await fulfillment(of: [done], timeout: 5)
        withExtendedLifetime(subscription) {}
        XCTAssertEqual(recorder.results.count, 1)
        XCTAssertEqual((recorder.results.first?.error as? URLError)?.code, .cancelled)
        XCTAssertTrue(recorder.failed)
        XCTAssertEqual(try String(contentsOf: fixture.destination, encoding: .utf8), "previous-complete-book")
    }

    func testCancellationFromWaitingForResponseDeliversOneTerminal() async throws {
        let fixture = try fixture("complete", existing: true), recorder = DeliveryTerminalRecorder()
        let done = expectation(description: "Cancellation during activation")
        let terminalSubscription = subscribe(fixture.task, recorder: recorder, completion: done)
        let cancellingSubscription = fixture.task.publisher.sink(
            receiveCompletion: { _ in },
            receiveValue: { [weak task = fixture.task] progress in
                if case .waitingForResponse = progress { task?.cancel() }
            }
        )

        fixture.task.resume()
        await fulfillment(of: [done], timeout: 5)
        withExtendedLifetime((terminalSubscription, cancellingSubscription)) {}
        XCTAssertEqual(recorder.results.count, 1)
        XCTAssertEqual((recorder.results.first?.error as? URLError)?.code, .cancelled)
        XCTAssertTrue(recorder.failed)
        XCTAssertEqual(try String(contentsOf: fixture.destination, encoding: .utf8), "previous-complete-book")
    }

    func testCancellationAfterDelegateInstallationSurvivesRepeatedResumeAndLateFile() async throws {
        var downloadFixture: Fixture? = try fixture("complete", existing: true)
        let recorder = DeliveryTerminalRecorder()
        let root = try XCTUnwrap(downloadFixture?.root)
        let destination = try XCTUnwrap(downloadFixture?.destination)
        let session = try XCTUnwrap(downloadFixture?.session)
        let nativeTask = try XCTUnwrap(downloadFixture?.task.downloadTask)
        weak var terminalWrapper = downloadFixture?.task
        let done = expectation(description: "Cancellation after delegate installation")
        var subscription: AnyCancellable? = subscribe(
            try XCTUnwrap(downloadFixture?.task), recorder: recorder, completion: done
        )
        var installedProxy: (any URLSessionTaskDelegate)?
        downloadFixture?.task.didInstallDelegate = { [weak task = downloadFixture?.task] in
            // Retain the actual installed proxy before cancellation. URLSession
            // can clear its delegate property after native completion.
            installedProxy = nativeTask.delegate
            task?.cancel()
        }

        downloadFixture?.task.resume()
        await fulfillment(of: [done], timeout: 5)
        downloadFixture?.task.resume()
        downloadFixture?.task.cancel()
        let late = root.appendingPathComponent("late.part")
        try Data("must-not-replace-the-winner".utf8).write(to: late)
        downloadFixture?.task.urlSession(session, downloadTask: nativeTask, didFinishDownloadingTo: late)

        XCTAssertEqual(recorder.results.count, 1)
        XCTAssertEqual((recorder.results.first?.error as? URLError)?.code, .cancelled)
        XCTAssertTrue(recorder.failed)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "previous-complete-book")
        XCTAssertEqual(try String(contentsOf: late, encoding: .utf8), "must-not-replace-the-winner")

        let nativeProxy = try XCTUnwrap(installedProxy)
        let nativeDownloadProxy = try XCTUnwrap(nativeProxy as? URLSessionDownloadDelegate)
        // Its terminal forwarding lease must release the wrapper while both
        // nativeTask and this actual installed proxy are still retained.
        subscription?.cancel()
        subscription = nil
        downloadFixture = nil
        for _ in 0..<100 where terminalWrapper != nil {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertNil(terminalWrapper)
        nativeProxy.urlSession?(session, task: nativeTask, didCompleteWithError: URLError(.cancelled))
        nativeDownloadProxy.urlSession(
            session, downloadTask: nativeTask, didFinishDownloadingTo: late
        )
        XCTAssertEqual(recorder.results.count, 1)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "previous-complete-book")
        XCTAssertEqual(try String(contentsOf: late, encoding: .utf8), "must-not-replace-the-winner")
        withExtendedLifetime((nativeTask, nativeProxy)) {}
    }

    func testCancelledActivatedNativeTaskDoesNotRetainTerminalWrapper() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeliveryScenarioURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://delivery.test/cancelled-activation")!
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let done = expectation(description: "Cancelled activated task terminal")
        weak var weakTask: URLResourceDownloadTask?
        var retainedNativeTask: URLSessionDownloadTask?

        autoreleasepool {
            let task = URLResourceDownloadTask(session: session, url: url, destination: destination,
                operationKey: DownloadOperationKey(sourceURL: url, destinationURL: destination))
            weakTask = task
            retainedNativeTask = task.downloadTask
            task.didInstallDelegate = { [weak task] in task?.cancel() }
            let subscription = task.publisher.sink(receiveCompletion: { _ in done.fulfill() },
                                                   receiveValue: { _ in })
            task.resume()
            withExtendedLifetime(subscription) {}
        }

        await fulfillment(of: [done], timeout: 5)
        // A native callback may still be leaving its stack after publication.
        for _ in 0..<100 where weakTask != nil {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertNil(weakTask)
        XCTAssertNotNil(retainedNativeTask)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        withExtendedLifetime(retainedNativeTask) {}
    }

    func testCancellationWithoutResumeDoesNotRetainWrapperThroughNativeTask() throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeliveryScenarioURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://delivery.test/never-resumed")!
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        weak var weakTask: URLResourceDownloadTask?

        autoreleasepool {
            let task = URLResourceDownloadTask(session: session, url: url, destination: destination,
                operationKey: DownloadOperationKey(sourceURL: url, destinationURL: destination))
            weakTask = task
            task.cancel()
            XCTAssertNil(task.downloadTask.delegate)
        }

        XCTAssertNil(weakTask)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testHTTPErrorKeepsTheExistingRetryAfterContract() async throws {
        let fixture = try fixture("retry?sig=private%2Ftoken"), recorder = DeliveryTerminalRecorder()
        let done = expectation(description: "HTTP retry metadata")
        let subscription = subscribe(fixture.task, recorder: recorder, completion: done)
        fixture.task.resume()
        await fulfillment(of: [done], timeout: 5)
        withExtendedLifetime(subscription) {}
        XCTAssertEqual(recorder.results.count, 1)
        let error = try XCTUnwrap(recorder.results.first?.error as? URLResourceDownloadHTTPError)
        XCTAssertEqual(error.statusCode, 503)
        XCTAssertEqual(error.retryAfterSeconds, 7)
        XCTAssertEqual(error.url?.absoluteString, "https://delivery.test/retry?sig=private%2Ftoken")
        XCTAssertTrue(error.localizedDescription.contains("https://delivery.test/retry"))
        XCTAssertFalse(error.localizedDescription.contains("private%2Ftoken"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.path))
    }
}

private final class DeliveryTerminalRecorder: @unchecked Sendable {
    struct Result {
        let destination: URL?
        let etag: String?
        let modifiedAt: Date?
        let responseURL: URL?
        let error: (any Error)?
    }
    private let lock = NSLock()
    private var stored: [Result] = []
    private var failure = false
    func record(destination: URL?, etag: String?, modifiedAt: Date?, responseURL: URL?, error: (any Error)?) {
        lock.lock(); defer { lock.unlock() }
        stored.append(Result(destination: destination, etag: etag, modifiedAt: modifiedAt, responseURL: responseURL, error: error))
    }
    func complete(_ completion: Subscribers.Completion<Error>) {
        lock.lock(); defer { lock.unlock() }
        if case .failure = completion { failure = true }
    }
    var results: [Result] { lock.lock(); defer { lock.unlock() }; return stored }
    var failed: Bool { lock.lock(); defer { lock.unlock() }; return failure }
}
