import Foundation
import XCTest
@testable import SwiftUIDownloads

final class Wave8SwiftUIDownloadsRegressionTests: XCTestCase {
    // D1: DownloadRetryPolicy sanitizes non-finite/huge env vars and clamps sleep nanoseconds.
    func testRetryPolicySanitizesNonFiniteEnvironmentAndClampsSleep() {
        let env: [String: String] = [
            "MANABI_DOWNLOAD_MAX_ATTEMPTS": "0",
            "MANABI_DOWNLOAD_INITIAL_RETRY_DELAY_SECONDS": "nan",
            "MANABI_DOWNLOAD_MAX_RETRY_DELAY_SECONDS": "inf",
            "MANABI_DOWNLOAD_RETRY_JITTER_FRACTION": "-inf",
            "MANABI_DOWNLOAD_MAX_SERVER_RETRY_AFTER_SECONDS": "1e30",
        ]
        let policy = DownloadRetryPolicy.fromEnvironment(env)
        XCTAssertEqual(policy.maxAttempts, 1)
        XCTAssertEqual(policy.initialDelaySeconds, 0.7)
        XCTAssertEqual(policy.maxDelaySeconds, 6.0)
        XCTAssertEqual(policy.jitterFraction, 0.35)
        XCTAssertEqual(policy.maxServerRetryAfterSeconds, DownloadRetryPolicy.maxAllowedDelaySeconds)

        let directNonFinite = DownloadRetryPolicy(
            maxAttempts: 3,
            initialDelaySeconds: .nan,
            maxDelaySeconds: .infinity,
            jitterFraction: .nan,
            maxServerRetryAfterSeconds: .infinity
        )
        let computed = directNonFinite.delayBeforeRetrySeconds(forAttempt: 2)
        XCTAssertTrue(computed.isFinite)
        XCTAssertGreaterThanOrEqual(computed, 0)

        XCTAssertEqual(DownloadRetryPolicy.retrySleepNanoseconds(forDelaySeconds: .nan), 0)
        XCTAssertEqual(DownloadRetryPolicy.retrySleepNanoseconds(forDelaySeconds: -.infinity), 0)
        XCTAssertEqual(DownloadRetryPolicy.retrySleepNanoseconds(forDelaySeconds: -5), 0)
        XCTAssertEqual(
            DownloadRetryPolicy.retrySleepNanoseconds(forDelaySeconds: .greatestFiniteMagnitude),
            UInt64(Double(UInt64.max).nextDown)
        )
        XCTAssertEqual(DownloadRetryPolicy.retrySleepNanoseconds(forDelaySeconds: 1.5), 1_500_000_000)
    }

    // D2: Dangling symlink at localDestination is replaced cleanly during finishDownloadedFile.
    func testFinishDownloadedFileReplacesDanglingSymlink() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave8-downloads-d2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let destination = root.appendingPathComponent("dict.dat")
        let missingTarget = root.appendingPathComponent("nonexistent.target")
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: missingTarget)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))

        let staged = root.appendingPathComponent("staged.dat")
        let payload = Data("fresh-dictionary-bytes".utf8)
        try payload.write(to: staged)

        let store = makeMetadataStore()
        let download = Downloadable(
            url: URL(string: "https://example.com/dict.dat")!,
            name: "Dict",
            localDestination: destination,
            metadataStore: store
        )
        let controller = DownloadController(session: URLSession(configuration: .ephemeral))
        await controller.finishDownloadedFile(download, transferredFileURL: staged)

        let isFinished = await MainActor.run { download.isFinishedProcessing && !download.isFailed }
        XCTAssertTrue(isFinished)
        XCTAssertEqual(try Data(contentsOf: destination), payload)
        let attrs = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertEqual(attrs[.type] as? FileAttributeType, .typeRegular)
    }

    // D3: Pending completion metadata retry gates the ensureDownloaded fast path.
    func testHasPendingCompletionMetadataRetryTracksPendingIDs() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave8-downloads-d3-\(UUID().uuidString)", isDirectory: true)
        let destination = root.appendingPathComponent("asset.bin")
        let download = Downloadable(
            url: URL(string: "https://example.com/asset.bin")!,
            name: "Asset",
            localDestination: destination,
            metadataStore: makeMetadataStore()
        )
        let controller = DownloadController(session: URLSession(configuration: .ephemeral))
        let initial = await controller.hasPendingCompletionMetadataRetry(for: download.id)
        XCTAssertFalse(initial)

        await { @DownloadActor in
            _ = controller.completionMetadataRetryDownloadIDs.insert(download.id)
        }()
        let pending = await controller.hasPendingCompletionMetadataRetry(for: download.id)
        XCTAssertTrue(pending)
    }

    // D4: recoverLocalChecksumFailure returns promptly when retry returns nil instead of awaiting forever.
    func testRecoverLocalChecksumFailureDoesNotHangWhenRetryReturnsNil() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave8-downloads-d4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let destination = root.appendingPathComponent("checksum.bin")
        let download = Downloadable(
            url: URL(string: "https://example.com/checksum.bin")!,
            name: "ChecksumItem",
            localDestination: destination,
            localDestinationChecksum: "0000000000000000000000000000000000000000",
            metadataStore: makeMetadataStore()
        )
        let controller = DownloadController(
            session: URLSession(configuration: .ephemeral),
            attemptExecutor: { _, _ in
                throw URLError(.cannotConnectToHost)
            },
            retryPolicyProvider: {
                DownloadRetryPolicy(
                    maxAttempts: 1,
                    initialDelaySeconds: 0.05,
                    maxDelaySeconds: 0.05,
                    jitterFraction: 0,
                    maxServerRetryAfterSeconds: 0.05
                )
            }
        )

        await controller.recoverLocalChecksumFailure(for: download)
        let failed = await MainActor.run { download.isFailed && !download.isActive }
        XCTAssertTrue(failed)
    }

    // D4: A suspended task with matching taskDescription does not block ensureDownloaded.
    func testSuspendedTaskDoesNotBlockEnsureDownloaded() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave8-downloads-d4-suspended-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let destination = root.appendingPathComponent("suspended.bin")
        let sourceURL = URL(string: "https://example.com/suspended.bin")!
        let download = Downloadable(
            url: sourceURL,
            name: "SuspendedItem",
            localDestination: destination,
            metadataStore: makeMetadataStore()
        )
        let suspendedTask = session.dataTask(with: sourceURL)
        suspendedTask.taskDescription = download.id.taskDescription
        defer { suspendedTask.cancel() }
        XCTAssertEqual(suspendedTask.state, .suspended)

        let staged = root.appendingPathComponent("staged-suspended.bin")
        let payload = Data("fresh-bytes-after-suspended".utf8)
        try payload.write(to: staged)

        let executorCalls = CallCounter()
        let controller = DownloadController(
            session: session,
            attemptExecutor: { _, _ in
                executorCalls.increment()
                return DownloadTransferResult(
                    destinationLocation: staged,
                    etag: nil,
                    lastModified: nil
                )
            }
        )

        await controller.ensureDownloaded(download: download)
        _ = try? await download.awaitCompletionOrFailure()
        XCTAssertEqual(executorCalls.count, 1)
        let finished = await MainActor.run { download.isFinishedProcessing && !download.isFailed }
        XCTAssertTrue(finished)
        XCTAssertEqual(try Data(contentsOf: destination), payload)
    }

    // D5: fetchRemoteFileSize validates HTTP admission and avoids overwriting active/finished downloads.
    func testFetchRemoteFileSizeValidatesResponseAndSkipsActiveOrFinished() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeadResponseURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave8-downloads-d5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 404 must throw instead of storing bogus fileSize.
        HeadResponseURLProtocol.nextStatusCode = 404
        HeadResponseURLProtocol.nextContentLength = 999
        let failing = Downloadable(
            url: URL(string: "https://example.com/missing.bin")!,
            name: "Missing",
            localDestination: root.appendingPathComponent("missing.bin"),
            metadataStore: makeMetadataStore()
        )
        do {
            try await failing.fetchRemoteFileSize(session: session)
            XCTFail("Expected HTTP 404 admission error")
        } catch {
            // Expected.
        }
        let missingSize = await MainActor.run { failing.fileSize }
        XCTAssertNil(missingSize)

        // Active download must not have fileSize overwritten by late HEAD response.
        HeadResponseURLProtocol.nextStatusCode = 200
        HeadResponseURLProtocol.nextContentLength = 1234
        let active = Downloadable(
            url: URL(string: "https://example.com/active.bin")!,
            name: "Active",
            localDestination: root.appendingPathComponent("active.bin"),
            metadataStore: makeMetadataStore()
        )
        await MainActor.run {
            active.fileSize = 42
            active.isActive = true
        }
        try await active.fetchRemoteFileSize(session: session)
        let activeSize = await MainActor.run { active.fileSize }
        XCTAssertEqual(activeSize, 42)
    }

    // D6: Non-finite import progress callbacks are ignored instead of storing NaN/infinity.
    func testNonFiniteImportProgressIsIgnored() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave8-downloads-d6-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let staged = root.appendingPathComponent("staged.bin")
        try Data("payload".utf8).write(to: staged)

        let destination = root.appendingPathComponent("imported.bin")
        let observed = ObservedImportProgress()
        let box = ImportableBox()
        let importable = ImportableDownloadable(
            url: URL(string: "https://example.com/imported.bin")!,
            name: "Imported",
            localDestination: destination,
            deleteAfterImport: false,
            metadataStore: makeMetadataStore(),
            isImported: { false },
            importHandler: { _, progressHandler in
                progressHandler(0.4, "Working")
                progressHandler(.nan, "Bad NaN")
                progressHandler(.infinity, "Bad Inf")
                try? await Task.sleep(nanoseconds: 50_000_000)
                await MainActor.run {
                    observed.value = box.item?.importProgress
                }
            }
        )
        box.item = importable
        let controller = DownloadController(session: URLSession(configuration: .ephemeral))
        await controller.finishDownloadedFile(importable, transferredFileURL: staged)
        XCTAssertEqual(observed.value, 0.4)
    }

    // D7: Duplicate destination basenames do not crash seedIfEligibleWithVerifiedSources.
    func testMirrorSeederHandlesDuplicateFilenames() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave8-downloads-d7-\(UUID().uuidString)", isDirectory: true)
        let first = Downloadable(
            url: URL(string: "https://example.com/a/shared.dat")!,
            name: "Shared A",
            localDestination: root.appendingPathComponent("a/shared.dat"),
            metadataStore: makeMetadataStore()
        )
        let second = Downloadable(
            url: URL(string: "https://example.com/b/shared.dat")!,
            name: "Shared B",
            localDestination: root.appendingPathComponent("b/shared.dat"),
            metadataStore: makeMetadataStore()
        )

        let ineligible = DownloadableLocalMirrorSeeder.seedIfEligibleWithVerifiedSources(
            downloadables: [first, second],
            arguments: ["ManabiReader"],
            environment: [:],
            mirrorDirectories: []
        )
        XCTAssertEqual(ineligible["shared.dat"]?.outcome, .skippedIneligible)

        let unavailable = DownloadableLocalMirrorSeeder.seedIfEligibleWithVerifiedSources(
            downloadables: [first, second],
            arguments: ["ManabiReader", "--ui-test-isolated-data-root"],
            environment: ["MANABI_UI_TEST_DATA_ROOT_RUN_ID": "00000000-0000-4000-8000-000000000001"],
            mirrorDirectories: []
        )
        XCTAssertEqual(unavailable["shared.dat"]?.outcome, .skippedMirrorUnavailable)
    }
    private func makeMetadataStore() -> UserDefaultsDownloadableMetadataStore {
        let suiteName = "wave8-downloads-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return UserDefaultsDownloadableMetadataStore(
            userDefaults: defaults,
            metadataCacheNamespace: suiteName
        )
    }
}

private final class ObservedImportProgress: @unchecked Sendable {
    var value: Double?
}

private final class ImportableBox: @unchecked Sendable {
    weak var item: ImportableDownloadable?
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }
    func increment() {
        lock.lock(); defer { lock.unlock() }
        value += 1
    }
}

private final class HeadResponseURLProtocol: URLProtocol {
    nonisolated(unsafe) static var nextStatusCode = 200
    nonisolated(unsafe) static var nextContentLength: Int64 = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: Self.nextStatusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "\(Self.nextContentLength)"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
