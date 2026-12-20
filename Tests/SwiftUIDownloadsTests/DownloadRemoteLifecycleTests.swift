import Compression
import CryptoKit
import XCTest
@testable import SwiftUIDownloads

private func sha1Hex(_ data: Data) -> String {
    Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private final class UnavailableHEADURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 503,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class HangingDownloadURLProtocol: URLProtocol {
    nonisolated(unsafe) static var didStart: (() -> Void)?
    nonisolated(unsafe) static var didStop: (() -> Void)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.didStart?()
    }

    override func stopLoading() {
        Self.didStop?()
    }
}

private final class ModifiedHEADURLProtocol: URLProtocol {
    nonisolated(unsafe) static var didStart: (() -> Void)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.didStart?()
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "ETag": "new-etag",
                "Last-Modified": "Wed, 01 Jan 2031 00:00:00 GMT",
            ]
        )!
        client?.urlProtocol(
            self,
            didReceive: response,
            cacheStoragePolicy: .notAllowed
        )
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class HEADRequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func recordRequest() {
        lock.lock()
        defer { lock.unlock() }
        count += 1
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

#if DEBUG
private actor BackgroundHEADDrainGate {
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
#endif

private final class UnknownLengthHEADURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Transfer-Encoding": "chunked"]
        )!
        client?.urlProtocol(
            self,
            didReceive: response,
            cacheStoragePolicy: .notAllowed
        )
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class ETagOnlyHEADURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["ETag": "remote-b"]
        )!
        client?.urlProtocol(
            self,
            didReceive: response,
            cacheStoragePolicy: .notAllowed
        )
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class LastModifiedOnlyHEADURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Last-Modified": "Wed, 01 Jan 2031 00:00:00 GMT",
            ]
        )!
        client?.urlProtocol(
            self,
            didReceive: response,
            cacheStoragePolicy: .notAllowed
        )
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class SuccessfulGETURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "ETag": "get-response-etag",
                "Last-Modified": "Wed, 01 Jan 2031 00:00:00 GMT",
            ]
        )!
        client?.urlProtocol(
            self,
            didReceive: response,
            cacheStoragePolicy: .notAllowed
        )
        client?.urlProtocol(
            self,
            didLoad: Data("get-response-payload".utf8)
        )
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class EffectiveValidatorURLProtocol: URLProtocol {
    struct Response {
        let url: URL
        let headETag: String
        let headLastModified: String
        let getStatus: Int
    }

    private struct Fixture {
        let response: Response
        var methods: [String] = []
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [URL: Fixture] = [:]
    static let downloadedBytes = Data("updated effective resource".utf8)

    static func register(_ response: Response, for requestURL: URL) {
        lock.withLock { fixtures[requestURL] = Fixture(response: response) }
    }

    static func unregister(_ requestURL: URL) {
        lock.withLock { fixtures[requestURL] = nil }
    }

    static func methods(for requestURL: URL) -> [String] {
        lock.withLock { fixtures[requestURL]?.methods ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let method = request.httpMethod ?? "GET"
        guard let url = request.url,
              let response = Self.lock.withLock({
                  Self.fixtures[url]?.methods.append(method)
                  return Self.fixtures[url]?.response
              }), method == "HEAD" || method == "GET" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let headers = method == "HEAD"
            ? ["ETag": response.headETag, "Last-Modified": response.headLastModified]
            : ["ETag": "\"get-v2\"", "Last-Modified": "Sun, 06 Nov 1994 09:49:37 GMT"]
        // Exercise admission of a final response URL through URLSession
        // without relying on a custom URLProtocol redirect callback.
        guard let httpResponse = HTTPURLResponse(
            url: response.url, statusCode: method == "HEAD" ? 200 : response.getStatus,
            httpVersion: "HTTP/1.1", headerFields: headers
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: httpResponse, cacheStoragePolicy: .notAllowed)
        if method == "GET" {
            client?.urlProtocol(self, didLoad: Self.downloadedBytes)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private actor DeletedValidatorSourceImport {
    private(set) var payloads: [Data] = []

    func hasImported() -> Bool { !payloads.isEmpty }

    func recordImport(from source: URL) throws {
        payloads.append(try Data(contentsOf: source))
    }
}

private actor EmptyCompressedRemoteAttemptExecutor {
    private var invocationCount = 0

    func execute(
        download: Downloadable,
        session _: URLSession
    ) async throws -> DownloadTransferResult {
        invocationCount += 1
        try Data().write(to: download.compressedFileURL, options: .atomic)
        await MainActor.run {
            download.downloadProgress = .completed(
                destinationLocation: download.compressedFileURL,
                etag: "new-etag",
                error: nil
            )
            download.isActive = false
            download.isFailed = false
            download.isFinishedDownloading = true
        }
        return DownloadTransferResult(
            destinationLocation: download.compressedFileURL,
            etag: "new-etag",
            lastModified: nil
        )
    }

    func count() -> Int { invocationCount }
}

private actor SuccessfulRemoteAttemptExecutor {
    private let etag: String?
    private let lastModified: Date?
    private let payload: Data
    private var invocationCount = 0

    init(
        etag: String? = nil,
        lastModified: Date? = nil,
        payload: Data = Data("replacement-payload".utf8)
    ) {
        self.etag = etag
        self.lastModified = lastModified
        self.payload = payload
    }

    func execute(
        download: Downloadable,
        session _: URLSession
    ) async throws -> DownloadTransferResult {
        invocationCount += 1
        try payload.write(
            to: download.localDestination,
            options: .atomic
        )
        await MainActor.run {
            download.downloadProgress = .completed(
                destinationLocation: download.localDestination,
                etag: etag,
                error: nil
            )
            download.isActive = false
            download.isFailed = false
            download.isFinishedDownloading = true
        }
        return DownloadTransferResult(
            destinationLocation: download.localDestination,
            etag: etag,
            lastModified: lastModified
        )
    }

    func count() -> Int { invocationCount }
}

private enum ValidatorMetadataStoreError: Error {
    case injectedLoadFailure
}

private final class ValidatorMetadataBacking: @unchecked Sendable {
    private let lock = NSLock()
    private var metadata: DownloadMetadata
    private var remainingLoadFailures: Int

    init(
        metadata: DownloadMetadata = DownloadMetadata(),
        loadFailureCount: Int
    ) {
        self.metadata = metadata
        remainingLoadFailures = loadFailureCount
    }

    func load() throws -> DownloadMetadata {
        lock.lock()
        defer { lock.unlock() }
        if remainingLoadFailures > 0 {
            remainingLoadFailures -= 1
            throw ValidatorMetadataStoreError.injectedLoadFailure
        }
        return metadata
    }

    func update(_ body: (inout DownloadMetadata) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&metadata)
    }
}

private struct ValidatorMetadataStore: DownloadableMetadataStore {
    let metadataCacheNamespace: String
    let backing: ValidatorMetadataBacking

    init(backing: ValidatorMetadataBacking) {
        self.backing = backing
        metadataCacheNamespace = "validator-metadata-\(UUID().uuidString)"
    }

    func loadMetadata(for _: URL) throws -> DownloadMetadata {
        try backing.load()
    }

    func saveMetadata(
        _ metadata: DownloadMetadata,
        fields: DownloadMetadataFields,
        for _: URL
    ) {
        backing.update { storedMetadata in
            if fields.contains(.lastDownloadedETag) {
                storedMetadata.lastDownloadedETag = metadata.lastDownloadedETag
            }
            if fields.contains(.lastCheckedETagAt) {
                storedMetadata.lastCheckedETagAt = metadata.lastCheckedETagAt
            }
            if fields.contains(.lastDownloadedAt) {
                storedMetadata.lastDownloadedAt = metadata.lastDownloadedAt
            }
            if fields.contains(.lastModifiedAt) {
                storedMetadata.lastModifiedAt = metadata.lastModifiedAt
            }
        }
    }

    func lastDownloadedETag(for _: URL) -> String? {
        try? backing.load().lastDownloadedETag
    }

    func setLastDownloadedETag(_ etag: String?, for _: URL) {
        backing.update { $0.lastDownloadedETag = etag }
    }

    func lastCheckedETagAt(for _: URL) -> Date? {
        try? backing.load().lastCheckedETagAt
    }

    func setLastCheckedETagAt(_ date: Date?, for _: URL) {
        backing.update { $0.lastCheckedETagAt = date }
    }

    func lastDownloaded(for _: URL) -> Date? {
        try? backing.load().lastDownloadedAt
    }

    func setLastDownloaded(_ date: Date?, for _: URL) {
        backing.update { $0.lastDownloadedAt = date }
    }

    func lastModifiedAt(for _: URL) -> Date? {
        try? backing.load().lastModifiedAt
    }

    func setLastModifiedAt(_ date: Date?, for _: URL) {
        backing.update { $0.lastModifiedAt = date }
    }
}

final class DownloadRemoteLifecycleTests: XCTestCase {

#if DEBUG
    func testInstalledArtifactReceiptSurvivesFileSystemNumberDriftAndTransientReadError() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftui-downloads-receipt-resilience-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "receipt-resilience-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let payload = Data("animcjk-unpinned-archive".utf8)
        let destination = root.appendingPathComponent("animcjk.tar")
        try payload.write(to: destination)
        let source = try XCTUnwrap(URL(string: "https://swiftui-downloads-receipt.test/animcjk.tar"))
        let store = UserDefaultsDownloadableMetadataStore(
            userDefaults: defaults,
            metadataCacheNamespace: suiteName
        )
        let download = Downloadable(
            url: source,
            name: "AnimCJK",
            localDestination: destination,
            metadataStore: store
        )
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(session: session)
        await controller.finishDownload(download, etag: "\"etag-1\"")

        let originalReceipt = try XCTUnwrap(
            try store.installedArtifactReceipt(sourceURL: source, destinationURL: destination)
        )
        // Simulate an OS reboot/volume remount shifting fileSystemNumber (st_dev) while
        // size, mtime, inode, and SHA-256 remain identical.
        let driftedReceipt = InstalledArtifactReceipt(
            schemaVersion: originalReceipt.schemaVersion,
            requestedSourceURL: originalReceipt.requestedSourceURL,
            finalResponseURL: originalReceipt.finalResponseURL,
            destinationURL: originalReceipt.destinationURL,
            sha256Digest: originalReceipt.sha256Digest,
            byteCount: originalReceipt.byteCount,
            modificationTimeIntervalSince1970: originalReceipt.modificationTimeIntervalSince1970,
            fileSystemNumber: (originalReceipt.fileSystemNumber ?? 0) &+ 7,
            fileSystemFileNumber: originalReceipt.fileSystemFileNumber
        )
        try store.saveInstalledArtifactReceipt(driftedReceipt, sourceURL: source, destinationURL: destination)

        let validatedAfterDrift = download.validInstalledArtifactReceipt()
        XCTAssertNotNil(validatedAfterDrift)
        XCTAssertEqual(validatedAfterDrift?.fileSystemNumber, originalReceipt.fileSystemNumber)

        // Simulate a transient unreadable file (e.g. Data Protection while device is locked):
        // validation returns nil, but must NOT permanently delete the durable receipt.
#if canImport(Darwin)
        try XCTSkipIf(geteuid() == 0, "chmod 000 does not block file reads when running as root")
#endif
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: destination.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destination.path)
        }
        XCTAssertNil(download.validInstalledArtifactReceipt())
        XCTAssertTrue(download.hasTransientlyUnreadableInstalledArtifactReceipt())
        XCTAssertNotNil(
            try store.installedArtifactReceipt(sourceURL: source, destinationURL: destination),
            "Transient read failure must preserve stored receipt instead of forcing a redownload"
        )

        // Ensure `ensureDownloaded` also defers instead of triggering a network redownload
        // while the installed artifact is transiently unreadable (e.g. Data Protection locked).
        let attemptExecutor = SuccessfulRemoteAttemptExecutor(etag: "remote-redownload", payload: Data("unexpected".utf8))
        let guardedController = DownloadController(
            session: session,
            attemptExecutor: { download, session in
                try await attemptExecutor.execute(download: download, session: session)
            }
        )
        await guardedController.ensureDownloaded(download: download)
        let lockedAttemptCount = await attemptExecutor.count()
        XCTAssertEqual(lockedAttemptCount, 0, "Transient read failure must not trigger a network redownload")
        XCTAssertNotNil(try store.installedArtifactReceipt(sourceURL: source, destinationURL: destination))

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destination.path)
        XCTAssertNotNil(download.validInstalledArtifactReceipt())
        XCTAssertFalse(download.hasTransientlyUnreadableInstalledArtifactReceipt())
    }

    func testTransientReadErrorOnImportableInArrayEnsureDownloadedDoesNotHangAndPreservesDestination() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftui-downloads-importable-transient-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "importable-transient-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let payload = Data("importable-unpinned-archive".utf8)
        let destination = root.appendingPathComponent("archive.tar")
        try payload.write(to: destination)
        let source = try XCTUnwrap(URL(string: "https://swiftui-downloads-importable.test/archive.tar"))
        let store = UserDefaultsDownloadableMetadataStore(
            userDefaults: defaults,
            metadataCacheNamespace: suiteName
        )

        let setupConfiguration = URLSessionConfiguration.ephemeral
        setupConfiguration.protocolClasses = [UnavailableHEADURLProtocol.self]
        let setupSession = URLSession(configuration: setupConfiguration)
        defer { setupSession.invalidateAndCancel() }
        let setupController = DownloadController(session: setupSession)
        let initialDownload = ImportableDownloadable(
            url: source,
            name: "Importable Archive",
            localDestination: destination,
            deleteAfterImport: false,
            metadataStore: store,
            isImported: { true },
            importHandler: { _, _ in }
        )
        await setupController.finishDownload(initialDownload, etag: "\"etag-1\"")
        XCTAssertNotNil(try store.installedArtifactReceipt(sourceURL: source, destinationURL: destination))

#if canImport(Darwin)
        try XCTSkipIf(geteuid() == 0, "chmod 000 does not block file reads when running as root")
#endif
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: destination.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destination.path)
        }

        let importCounter = HEADRequestCounter()
        let relaunchDownload = ImportableDownloadable(
            url: source,
            name: "Importable Archive Relaunch",
            localDestination: destination,
            deleteAfterImport: false,
            metadataStore: store,
            isImported: { false },
            importHandler: { _, _ in
                importCounter.recordRequest()
            }
        )
        let attemptExecutor = SuccessfulRemoteAttemptExecutor(
            etag: "remote-redownload",
            payload: Data("unexpected".utf8)
        )
        let controller = DownloadController(
            session: setupSession,
            attemptExecutor: { download, session in
                try await attemptExecutor.execute(download: download, session: session)
            }
        )

        let settled = expectation(description: "ensureDownloaded([importable]) settles without hanging on transient read error")
        let ensureTask = Task {
            await controller.ensureDownloaded([relaunchDownload])
            settled.fulfill()
        }
        let result = await XCTWaiter.fulfillment(of: [settled], timeout: 5)
        if result != .completed {
            ensureTask.cancel()
        }
        await ensureTask.value
        XCTAssertEqual(result, .completed, "ensureDownloaded([importable]) must not hang forever when deferred on transient read error")
        let attemptCount = await attemptExecutor.count()
        XCTAssertEqual(attemptCount, 0)
        XCTAssertEqual(importCounter.requestCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertNotNil(try store.installedArtifactReceipt(sourceURL: source, destinationURL: destination))

        // Direct finishDownload on a transiently unreadable unpinned destination must also preserve it.
        await controller.finishDownload(relaunchDownload, recordSuccessfulDownload: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertNotNil(try store.installedArtifactReceipt(sourceURL: source, destinationURL: destination))

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destination.path)
        XCTAssertEqual(try Data(contentsOf: destination), payload)
        await controller.ensureDownloaded([relaunchDownload])
        XCTAssertEqual(importCounter.requestCount, 1)
        let recoveredState = await MainActor.run { (relaunchDownload.isFinishedProcessing, relaunchDownload.isFailed) }
        XCTAssertTrue(recoveredState.0)
        XCTAssertFalse(recoveredState.1)
    }

    func testHasProcessableLocalArtifactReturnsFalseOnTransientReceiptReadErrorEvenWithCompressedArchive() async throws {
#if canImport(Darwin)
        try XCTSkipIf(geteuid() == 0, "chmod 000 does not block file reads when running as root")
#endif
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftui-downloads-processable-transient-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "processable-transient-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let payload = Data("installed-payload".utf8)
        let compressedPayload = try payload.compressed(using: COMPRESSION_BROTLI)
        let destination = root.appendingPathComponent("archive.txt")
        try payload.write(to: destination)
        let source = try XCTUnwrap(URL(string: "https://processable-transient.test/archive.txt.br"))
        let store = UserDefaultsDownloadableMetadataStore(
            userDefaults: defaults,
            metadataCacheNamespace: suiteName
        )
        let download = Downloadable(
            url: source,
            name: "Transient Processable Check",
            localDestination: destination,
            metadataStore: store
        )

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(session: session)
        await controller.finishDownload(download, etag: "\"etag-1\"")
        XCTAssertNotNil(download.validInstalledArtifactReceipt())

        // Leave a `.br` archive alongside the installed artifact, then make the installed
        // artifact transiently unreadable (e.g. Data Protection while locked).
        try compressedPayload.write(to: download.compressedFileURL)
        XCTAssertTrue(download.hasProcessableLocalArtifact())

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: destination.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destination.path)
        }
        XCTAssertTrue(download.hasTransientlyUnreadableInstalledArtifactReceipt())
        XCTAssertFalse(
            download.hasProcessableLocalArtifact(),
            "Transient receipt inspection errors must return false from hasProcessableLocalArtifact() consistently with inspectLocalArtifact(for:)"
        )

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destination.path)
        XCTAssertTrue(download.hasProcessableLocalArtifact())
    }

    func testFileMutationDuringIsImportedDoesNotBypassReceiptValidationOrMintReceipt() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftui-downloads-toctou-receipt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "toctou-receipt-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let originalPayload = Data("original-verified-bytes".utf8)
        let corruptedPayload = Data("corrupted-untrusted-replacement-bytes".utf8)
        let destination = root.appendingPathComponent("artifact.bin")
        try originalPayload.write(to: destination)
        let source = try XCTUnwrap(URL(string: "https://toctou-receipt.test/artifact.bin"))
        let store = UserDefaultsDownloadableMetadataStore(
            userDefaults: defaults,
            metadataCacheNamespace: suiteName
        )

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let setupController = DownloadController(session: session)
        let setupDownload = ImportableDownloadable(
            url: source,
            name: "Initial Artifact",
            localDestination: destination,
            deleteAfterImport: false,
            metadataStore: store,
            isImported: { true },
            importHandler: { _, _ in }
        )
        await setupController.finishDownload(setupDownload, etag: "\"etag-v1\"")
        let originalReceipt = try XCTUnwrap(
            try store.installedArtifactReceipt(sourceURL: source, destinationURL: destination)
        )

        let importCounter = HEADRequestCounter()
        let mutatedDownload = ImportableDownloadable(
            url: source,
            name: "Mutated During IsImported",
            localDestination: destination,
            deleteAfterImport: false,
            metadataStore: store,
            isImported: {
                // Simulate external overwrite while isImported() is suspended.
                try? corruptedPayload.write(to: destination, options: .atomic)
                return true
            },
            importHandler: { _, _ in
                importCounter.recordRequest()
            }
        )
        let controller = DownloadController(session: session)
        await controller.finishDownload(mutatedDownload, recordSuccessfulDownload: false)

        let state = await MainActor.run { (mutatedDownload.isFailed, mutatedDownload.isFinishedDownloading) }
        XCTAssertTrue(state.0, "Mutation during isImported() must fail validation instead of reusing stale receipt")
        XCTAssertFalse(state.1)
        XCTAssertEqual(importCounter.requestCount, 0, "Corrupted replacement must never be passed to importHandler")
        let storedReceipt = try store.installedArtifactReceipt(sourceURL: source, destinationURL: destination)
        XCTAssertNotEqual(
            storedReceipt?.byteCount,
            UInt64(corruptedPayload.count),
            "Must never mint a valid receipt for mutated bytes"
        )
        XCTAssertNil(mutatedDownload.validInstalledArtifactReceipt())
        _ = originalReceipt
    }

    func testFastPathImportableFileSystemNumberDriftRefreshesReceiptBeforeStrictCompletion() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftui-downloads-fastpath-fs-drift-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "fastpath-fs-drift-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let payload = Data("fastpath-importable-fs-drift-payload".utf8)
        let destination = root.appendingPathComponent("artifact.bin")
        try payload.write(to: destination)
        let source = try XCTUnwrap(URL(string: "https://fastpath-fs-drift.test/artifact.bin"))
        let store = UserDefaultsDownloadableMetadataStore(
            userDefaults: defaults,
            metadataCacheNamespace: suiteName
        )

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let setupController = DownloadController(session: session)
        let setupDownload = ImportableDownloadable(
            url: source,
            name: "Initial Fast-Path Artifact",
            localDestination: destination,
            deleteAfterImport: false,
            metadataStore: store,
            isImported: { true },
            importHandler: { _, _ in }
        )
        await setupController.finishDownload(
            setupDownload,
            etag: "\"etag-1\"",
            updatesRemoteModifiedAt: true
        )
        let originalReceipt = try XCTUnwrap(
            try store.installedArtifactReceipt(sourceURL: source, destinationURL: destination)
        )
        let originalFileSystemNumber = try XCTUnwrap(originalReceipt.fileSystemNumber)

        final class FileSystemNumberDeltaBox: @unchecked Sendable {
            private let lock = NSLock()
            private var delta: UInt64 = 0
            func set(_ newValue: UInt64) { lock.withLock { delta = newValue } }
            func current() -> UInt64 { lock.withLock { delta } }
        }
        let deltaBox = FileSystemNumberDeltaBox()
        let importCounter = HEADRequestCounter()
        let fastPathController = DownloadController(session: session)
        let fastPathDownload = ImportableDownloadable(
            url: source,
            name: "Fast-Path Drift Artifact",
            localDestination: destination,
            deleteAfterImport: false,
            metadataStore: store,
            isImported: {
                // Simulate fileSystemNumber (st_dev) shifting while suspended in isImported().
                deltaBox.set(17)
                return true
            },
            importHandler: { _, _ in
                importCounter.recordRequest()
            }
        )

        await DownloadController.$fileSystemNumberTransform.withValue({ raw in
            raw.map { $0 &+ deltaBox.current() }
        }) {
            await fastPathController.finishDownload(
                fastPathDownload,
                recordSuccessfulDownload: false
            )
        }

        XCTAssertEqual(importCounter.requestCount, 0, "Drifted fast-path importable must not re-run importer")
        let finalState = await MainActor.run {
            (
                fastPathDownload.isFinishedProcessing,
                fastPathDownload.isFailed,
                fastPathController.finishedDownloads.contains(fastPathDownload)
            )
        }
        XCTAssertTrue(finalState.0)
        XCTAssertFalse(
            finalState.1,
            "Fast-path importable completion must refresh drifted fileSystemNumber before strict completion"
        )
        XCTAssertTrue(finalState.2)
        let persisted = try XCTUnwrap(
            try store.installedArtifactReceipt(sourceURL: source, destinationURL: destination)
        )
        XCTAssertEqual(
            persisted.fileSystemNumber,
            originalFileSystemNumber &+ 17,
            "Fast-path importable completion must persist the refreshed fileSystemNumber"
        )
    }

    func testChecksumPinnedVerifiedDownloadSkipsSpuriousHEADRedownloadWhenETagMissing() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftui-downloads-pinned-head-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "pinned-head-skip-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let payload = Data("pinned-jmdict-v15-bytes".utf8)
        let destination = root.appendingPathComponent("jmdict-v15.realm")
        try payload.write(to: destination)
        let source = try XCTUnwrap(URL(string: "https://swiftui-downloads-pinned.test/jmdict-v15.realm"))
        let store = UserDefaultsDownloadableMetadataStore(
            userDefaults: defaults,
            metadataCacheNamespace: suiteName
        )
        let download = Downloadable(
            url: source,
            name: "Pinned JMDict",
            localDestination: destination,
            localDestinationChecksum: sha1Hex(payload),
            metadataStore: store
        )

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ETagOnlyHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let attemptExecutor = SuccessfulRemoteAttemptExecutor(etag: "remote-b", payload: Data("unexpected".utf8))
        let controller = DownloadController(
            session: session,
            attemptExecutor: { download, session in
                try await attemptExecutor.execute(download: download, session: session)
            }
        )

        await controller.ensureDownloaded(download: download)

        let attemptCount = await attemptExecutor.count()
        XCTAssertEqual(attemptCount, 0, "Verified SHA-1-pinned download must not redownload over missing ETag")
        XCTAssertEqual(try Data(contentsOf: destination), payload)
        XCTAssertTrue(download.hasVerifiedLocalDestinationChecksumMarker())
    }

    func testChecksumPinnedDeleteAfterImportSkipsRedundantRemoteHEADCheck() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftui-downloads-pinned-delete-after-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "pinned-delete-after-import-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let requests = HEADRequestCounter()
        ModifiedHEADURLProtocol.didStart = { requests.recordRequest() }
        defer { ModifiedHEADURLProtocol.didStart = nil }

        let payload = Data("pinned-importable-source".utf8)
        let destination = root.appendingPathComponent("pinned-import.bin")
        let source = try XCTUnwrap(URL(string: "https://pinned-delete-after-import.test/pinned-import.bin"))
        let store = UserDefaultsDownloadableMetadataStore(
            userDefaults: defaults,
            metadataCacheNamespace: suiteName
        )
        let download = ImportableDownloadable(
            url: source,
            name: "Pinned DeleteAfterImport",
            localDestination: destination,
            localDestinationChecksum: sha1Hex(payload),
            deleteAfterImport: true,
            metadataStore: store,
            isImported: { true },
            importHandler: { _, _ in }
        )

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModifiedHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let attemptExecutor = SuccessfulRemoteAttemptExecutor(etag: "remote-new", payload: payload)
        let controller = DownloadController(
            session: session,
            attemptExecutor: { download, session in
                try await attemptExecutor.execute(download: download, session: session)
            }
        )

        await controller.ensureDownloaded(download: download)

        XCTAssertEqual(requests.requestCount, 0, "Already-imported checksum-pinned deleteAfterImport artifact must skip remote HEAD check")
        let attemptCount = await attemptExecutor.count()
        XCTAssertEqual(attemptCount, 0)
        let state = await MainActor.run { (download.isFinishedProcessing, download.isFailed) }
        XCTAssertTrue(state.0)
        XCTAssertFalse(state.1)
    }

    func testRapidBackgroundToForegroundLifecycleTransitionsDoNotLeaveChecksPaused() async throws {
        let requests = HEADRequestCounter()
        ModifiedHEADURLProtocol.didStart = { requests.recordRequest() }
        defer { ModifiedHEADURLProtocol.didStart = nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModifiedHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(session: session)
        let download = Downloadable(
            url: URL(string: "https://rapid-lifecycle.test/payload.bin")!,
            name: "Rapid Lifecycle",
            localDestination: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathComponent("payload.bin")
        )

        // Rapid synchronous background -> foreground -> foreground burst before @DownloadActor runs.
        controller.enqueueAppLifecycleTransition(.background)
        controller.enqueueAppLifecycleTransition(.foreground)
        let burstDrain = controller.enqueueAppLifecycleTransition(.foreground)
        await burstDrain.value

        let pausedAfterBurst = await controller.isPausedForBackgrounding
        XCTAssertFalse(pausedAfterBurst, "Rapid background -> foreground burst must not leave remote modification checks paused")
        let burstCheck = await controller.checkRemoteModification(for: download)
        guard case .available = burstCheck else {
            return XCTFail("Remote modification check must remain available after rapid background -> foreground burst")
        }
        XCTAssertEqual(requests.requestCount, 1)

        // Foreground transition arriving while an active background drain is still unwinding.
        let captured = expectation(description: "background drain captured work")
        let gate = BackgroundHEADDrainGate()
        await Task { @DownloadActor in
            controller.backgroundDrainDidCaptureWork = {
                captured.fulfill()
                await gate.wait()
            }
        }.value

        controller.enqueueAppLifecycleTransition(.background)
        await fulfillment(of: [captured], timeout: 3)

        controller.enqueueAppLifecycleTransition(.foreground)
        let overlappingDrain = controller.enqueueAppLifecycleTransition(.foreground)
        await gate.release()
        await overlappingDrain.value

        let pausedAfterOverlap = await controller.isPausedForBackgrounding
        XCTAssertFalse(pausedAfterOverlap, "Foreground arriving during background drain must clear remoteModificationChecksPaused")
        let overlapCheck = await controller.checkRemoteModification(for: download)
        guard case .available = overlapCheck else {
            return XCTFail("Remote modification check must work after overlapping background -> foreground transition")
        }
        XCTAssertEqual(requests.requestCount, 2)
        await Task { @DownloadActor in
            controller.backgroundDrainDidCaptureWork = nil
        }.value

        // Direct background cancellation must not allow a subsequent foreground enqueue to be deduped while paused.
        await controller.cancelLongRunningWorkForBackgrounding()
        let pausedAfterDirect = await controller.isPausedForBackgrounding
        XCTAssertTrue(pausedAfterDirect)
        let recoveryDrain = controller.enqueueAppLifecycleTransition(.foreground)
        await recoveryDrain.value
        let pausedAfterRecovery = await controller.isPausedForBackgrounding
        XCTAssertFalse(pausedAfterRecovery)
    }

    func testBackgroundIntentFencesNewAdmissionsWhileForegroundRecoveryUnwinds() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftui-downloads-bg-fence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let requests = HEADRequestCounter()
        ModifiedHEADURLProtocol.didStart = { requests.recordRequest() }
        defer { ModifiedHEADURLProtocol.didStart = nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModifiedHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(session: session)

        let firstEntered = expectation(description: "first foreground recovery entered isImported")
        let firstGate = BackgroundHEADDrainGate()
        let firstDownload = ImportableDownloadable(
            url: URL(string: "https://bg-fence.test/import-1.bin")!,
            name: "Foreground Recovery Blocking Import 1",
            localDestination: root.appendingPathComponent("import-1.bin"),
            deleteAfterImport: true,
            isImported: {
                firstEntered.fulfill()
                await firstGate.wait()
                return true
            },
            importHandler: { _, _ in }
        )
        let probeDownload = Downloadable(
            url: URL(string: "https://bg-fence.test/probe.bin")!,
            name: "Background Probe",
            localDestination: root.appendingPathComponent("probe.bin")
        )

        await MainActor.run {
            firstDownload.isFailed = true
            controller.assuredDownloads.insert(firstDownload)
        }
        await controller.cancelLongRunningWorkForBackgrounding()

        _ = controller.enqueueAppLifecycleTransition(.foreground)
        await fulfillment(of: [firstEntered], timeout: 3)

        // Enqueue background while foreground recovery is still suspended in isImported.
        let backgroundDrain = controller.enqueueAppLifecycleTransition(.background)
        let pausedWhileUnwinding = await controller.isPausedForBackgrounding
        XCTAssertTrue(pausedWhileUnwinding, "Background intent must fence admissions immediately before foreground recovery finishes unwinding")
        let fencedCheck = await controller.checkRemoteModification(for: probeDownload)
        guard case .unavailable = fencedCheck else {
            await firstGate.release()
            await backgroundDrain.value
            return XCTFail("Remote modification check must be fenced while background intent is pending")
        }
        XCTAssertEqual(requests.requestCount, 0)

        await firstGate.release()
        await backgroundDrain.value
        let pausedAfterDrain = await controller.isPausedForBackgrounding
        XCTAssertTrue(pausedAfterDrain)

        // Direct background cancellation racing an in-flight enqueued foreground drain must not
        // allow the unwinding foreground drain to overwrite lastExecutedIntent to .foreground.
        let secondEntered = expectation(description: "second foreground recovery entered isImported")
        let secondGate = BackgroundHEADDrainGate()
        let secondDownload = ImportableDownloadable(
            url: URL(string: "https://bg-fence.test/import-2.bin")!,
            name: "Foreground Recovery Blocking Import 2",
            localDestination: root.appendingPathComponent("import-2.bin"),
            deleteAfterImport: true,
            isImported: {
                secondEntered.fulfill()
                await secondGate.wait()
                return true
            },
            importHandler: { _, _ in }
        )
        await MainActor.run {
            controller.assuredDownloads = [secondDownload]
            secondDownload.isFailed = true
        }

        let racedForegroundDrain = controller.enqueueAppLifecycleTransition(.foreground)
        await fulfillment(of: [secondEntered], timeout: 3)

        await controller.cancelLongRunningWorkForBackgrounding()
        await secondGate.release()
        await racedForegroundDrain.value

        let pausedAfterRace = await controller.isPausedForBackgrounding
        XCTAssertTrue(pausedAfterRace, "Direct background cancellation must remain paused after in-flight foreground drain unwinds")

        await MainActor.run {
            controller.assuredDownloads.removeAll()
        }
        let nextForegroundDrain = controller.enqueueAppLifecycleTransition(.foreground)
        await nextForegroundDrain.value
        let pausedAfterNextForeground = await controller.isPausedForBackgrounding
        XCTAssertFalse(pausedAfterNextForeground, "Subsequent foreground transition must not be deduped after direct background cancellation")
    }

    func testFollowUpForegroundNotificationWhileRecoverySuspendedDoesNotDoubleRunRecovery() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftui-downloads-fg-dedupe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(session: session)

        let firstEntered = expectation(description: "foreground recovery entered isImported")
        let gate = BackgroundHEADDrainGate()
        let isImportedCalls = HEADRequestCounter()
        let download = ImportableDownloadable(
            url: URL(string: "https://fg-dedupe.test/item.bin")!,
            name: "FG Dedupe Importable",
            localDestination: root.appendingPathComponent("item.bin"),
            deleteAfterImport: true,
            isImported: {
                isImportedCalls.recordRequest()
                if isImportedCalls.requestCount == 1 {
                    firstEntered.fulfill()
                    await gate.wait()
                }
                return true
            },
            importHandler: { _, _ in }
        )
        await MainActor.run {
            download.isFinishedProcessing = true
            controller.assuredDownloads.insert(download)
        }

        await controller.cancelLongRunningWorkForBackgrounding()
        // Simulate willEnterForeground starting recovery, then didBecomeActive arriving mid-recovery.
        let willEnterForegroundDrain = controller.enqueueAppLifecycleTransition(.foreground)
        await fulfillment(of: [firstEntered], timeout: 3)

        let didBecomeActiveDrain = controller.enqueueAppLifecycleTransition(.foreground)
        await gate.release()
        await willEnterForegroundDrain.value
        await didBecomeActiveDrain.value

        XCTAssertEqual(
            isImportedCalls.requestCount,
            1,
            "didBecomeActive arriving during in-flight willEnterForeground recovery must coalesce instead of running recovery twice"
        )
        let pausedAfter = await controller.isPausedForBackgrounding
        XCTAssertFalse(pausedAfter)
    }

    func testDeleteAfterImportAlreadyImportedRecoversCleanlyWithoutRedownloadOrStuckUnprocessedState() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftui-downloads-delete-after-import-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UnavailableHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let attemptExecutor = SuccessfulRemoteAttemptExecutor(etag: "remote-1", payload: Data("unexpected".utf8))
        let controller = DownloadController(
            session: session,
            attemptExecutor: { download, session in
                try await attemptExecutor.execute(download: download, session: session)
            }
        )
        let download = ImportableDownloadable(
            url: URL(string: "https://delete-after-import-recovery.test/data.bin")!,
            name: "DeleteAfterImport Recovery",
            localDestination: root.appendingPathComponent("data.bin"),
            deleteAfterImport: true,
            isImported: { true },
            importHandler: { _, _ in }
        )

        // Scenario 1: Previously assured but never marked processed (e.g. background pause before markDownloadAsProcessed).
        await MainActor.run {
            controller.assuredDownloads.insert(download)
            download.isFinishedProcessing = false
            download.isFailed = false
        }
        await controller.ensureDownloaded(download: download)
        let afterEnsure = await MainActor.run {
            (download.isFinishedProcessing, download.isFailed, controller.finishedDownloads.contains(download))
        }
        XCTAssertTrue(afterEnsure.0, "Subsequent ensureDownloaded must mark unprocessed deleteAfterImport item as processed")
        XCTAssertFalse(afterEnsure.1)
        XCTAssertTrue(afterEnsure.2)

        // Scenario 2: Failed already-imported deleteAfterImport item recovers on foregrounding without redownload.
        await MainActor.run {
            download.isFailed = true
            download.isFinishedProcessing = false
            controller.failedDownloads.insert(download)
            controller.finishedDownloads.remove(download)
        }
        await controller.resumeRecoverableDownloadsAfterForegrounding()
        let afterForeground = await MainActor.run {
            (download.isFinishedProcessing, download.isFailed, controller.finishedDownloads.contains(download))
        }
        XCTAssertTrue(afterForeground.0, "Foreground recovery must mark already-imported deleteAfterImport item as processed")
        XCTAssertFalse(afterForeground.1)
        XCTAssertTrue(afterForeground.2)
        let attemptCount = await attemptExecutor.count()
        XCTAssertEqual(attemptCount, 0, "Already-imported deleteAfterImport item must not redownload")
    }

    func testRapidBackgroundForegroundSequenceAfterCancelledRecoveryDoesNotDropNextForeground() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftui-downloads-bg-fg-bg-fg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(session: session)

        // Gen 1 (bg) -> Gen 2 (fg): establish a normally completed foreground intent.
        await controller.cancelLongRunningWorkForBackgrounding()
        await controller.enqueueAppLifecycleTransition(.foreground).value
        let pausedAfterGen2 = await controller.isPausedForBackgrounding
        XCTAssertFalse(pausedAfterGen2)

        let gen4Entered = expectation(description: "gen 4 foreground recovery entered isImported")
        let gen4Gate = BackgroundHEADDrainGate()
        let isImportedCalls = HEADRequestCounter()
        let download = ImportableDownloadable(
            url: URL(string: "https://rapid-bg-fg-bg-fg.test/item.bin")!,
            name: "Rapid BG-FG-BG-FG Importable",
            localDestination: root.appendingPathComponent("item.bin"),
            deleteAfterImport: true,
            isImported: {
                isImportedCalls.recordRequest()
                if isImportedCalls.requestCount == 1 {
                    gen4Entered.fulfill()
                    await gen4Gate.wait()
                }
                return true
            },
            importHandler: { _, _ in }
        )
        await MainActor.run {
            download.isFailed = true
            download.isFinishedProcessing = false
            controller.assuredDownloads.insert(download)
        }

        // Gen 3 (bg) held while Gen 4 (fg) arrives: Gen 3 unwinds with latestGeneration != 3.
        let gen3Captured = expectation(description: "gen 3 background drain captured work")
        let gen3Gate = BackgroundHEADDrainGate()
        await Task { @DownloadActor in
            controller.backgroundDrainDidCaptureWork = {
                gen3Captured.fulfill()
                await gen3Gate.wait()
            }
        }.value

        controller.enqueueAppLifecycleTransition(.background)
        await fulfillment(of: [gen3Captured], timeout: 3)

        // Clear the hook before releasing Gen 3 so any subsequent background drain is not held.
        await Task { @DownloadActor in
            controller.backgroundDrainDidCaptureWork = nil
        }.value
        controller.enqueueAppLifecycleTransition(.foreground)
        await gen3Gate.release()

        // Wait until Gen 4 is suspended mid-recovery inside isImported.
        await fulfillment(of: [gen4Entered], timeout: 3)

        // Synchronously enqueue Gen 5 (bg, cancels Gen 4) followed immediately by Gen 6 (fg).
        controller.enqueueAppLifecycleTransition(.background)
        let gen6Drain = controller.enqueueAppLifecycleTransition(.foreground)

        await gen4Gate.release()
        await gen6Drain.value

        XCTAssertEqual(
            isImportedCalls.requestCount,
            2,
            "Gen 6 foreground recovery must still execute after Gen 4 is cancelled mid-recovery"
        )
        let recoveredState = await MainActor.run {
            (download.isFinishedProcessing, download.isFailed, controller.finishedDownloads.contains(download))
        }
        XCTAssertTrue(recoveredState.0)
        XCTAssertFalse(recoveredState.1)
        XCTAssertTrue(recoveredState.2)
        let pausedAfterGen6 = await controller.isPausedForBackgrounding
        XCTAssertFalse(pausedAfterGen6)

        // Duplicate follow-up foreground with no intervening background must still coalesce.
        await controller.enqueueAppLifecycleTransition(.foreground).value
        XCTAssertEqual(
            isImportedCalls.requestCount,
            2,
            "Duplicate foreground after completed recovery with no intervening background must still coalesce"
        )
    }
#endif

    func testRemoteFileSizeLeavesUnknownContentLengthUnset() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UnknownLengthHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let download = Downloadable(
            url: URL(string: "https://content-length.test/payload")!,
            name: "Unknown length",
            localDestination: FileManager.default.temporaryDirectory
                .appendingPathComponent("missing-\(UUID().uuidString)")
        )

        try await download.fetchRemoteFileSize(session: session)

        let fileSize = await MainActor.run { download.fileSize }
        XCTAssertNil(fileSize)
    }

    func testDownloadableSetMembershipSurvivesDestinationCreation() throws {
        let manager = FileManager.default
        let destination = manager.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: false)
        let download = Downloadable(url: URL(string: "https://identity.test/catalog")!,
                                    name: "Catalog", localDestination: destination)
        let key = download.id
        var retained: Set<Downloadable> = [download]
        try manager.createDirectory(at: destination, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: destination) }
        XCTAssertEqual(download.id, key)
        XCTAssertTrue(retained.contains(download))
        XCTAssertFalse(retained.insert(download).inserted)
        XCTAssertEqual(retained.count, 1)
    }

    func testDownloadableIdentityUsesStandardizedSourceAndDestination() {
        let sourceURL = URL(string: "https://identity.test/catalog/../dictionary.zip")!
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("identity", isDirectory: true)
            .appendingPathComponent("../dictionary.zip")
        let renamed = Downloadable(
            url: sourceURL.standardized,
            name: "Renamed dictionary",
            localDestination: destination.standardizedFileURL
        )
        let original = Downloadable(
            url: sourceURL,
            name: "Original dictionary",
            localDestination: destination
        )
        let otherDestination = Downloadable(
            url: sourceURL,
            name: "Original dictionary",
            localDestination: destination.appendingPathExtension("other")
        )

        XCTAssertEqual(original.id, renamed.id)
        XCTAssertEqual(Set([original, renamed]).count, 1)
        XCTAssertNotEqual(original.id, otherDestination.id)
        XCTAssertEqual(Set([original, otherDestination]).count, 2)
        XCTAssertEqual(
            DownloadOperationKey(taskDescription: original.id.taskDescription),
            original.id
        )
    }

    func testExecutionConfigurationNormalizesEquivalentInputs() {
        let sourceURL = URL(string: "https://identity.test/dictionary.zip")!
        let destination = URL(fileURLWithPath: "/tmp/configuration/dictionary.zip")
        let first = Downloadable(
            url: sourceURL,
            mirrorURL: URL(string: "https://mirror.test/catalog/../dictionary.zip")!,
            name: "First",
            localDestination: destination,
            localDestinationChecksum: " ABCD ",
            preservedLocalArtifactDirectories: [
                URL(fileURLWithPath: "/tmp/generated/one/../two"),
                URL(fileURLWithPath: "/tmp/generated/three")
            ],
            metadataStore: UserDefaultsDownloadableMetadataStore(
                metadataCacheNamespace: "shared-namespace"
            )
        )
        let second = Downloadable(
            url: sourceURL,
            mirrorURL: URL(string: "https://mirror.test/dictionary.zip")!,
            name: "Second",
            localDestination: destination,
            localDestinationChecksum: "abcd",
            preservedLocalArtifactDirectories: [
                URL(fileURLWithPath: "/tmp/generated/three"),
                URL(fileURLWithPath: "/tmp/generated/two")
            ],
            metadataStore: UserDefaultsDownloadableMetadataStore(
                metadataCacheNamespace: "shared-namespace"
            )
        )

        XCTAssertEqual(first.executionConfigurationSignature, second.executionConfigurationSignature)
    }

    @MainActor
    func testExactDescriptorCancellationLeavesSameSourceOtherDestinationRunning() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HangingDownloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(session: session)
        let started = expectation(description: "Both destination variants started")
        started.expectedFulfillmentCount = 2
        HangingDownloadURLProtocol.didStart = { started.fulfill() }
        defer { HangingDownloadURLProtocol.didStart = nil }
        let sourceURL = URL(string: "https://cancellation.test/shared-source")!
        let firstDownload = Downloadable(
            url: sourceURL,
            name: "First",
            localDestination: URL(fileURLWithPath: "/tmp/first/shared-source")
        )
        let secondDownload = Downloadable(
            url: sourceURL,
            name: "Second",
            localDestination: URL(fileURLWithPath: "/tmp/second/shared-source")
        )
        let firstTask = session.dataTask(with: sourceURL)
        let secondTask = session.dataTask(with: sourceURL)
        firstTask.taskDescription = firstDownload.id.taskDescription
        secondTask.taskDescription = secondDownload.id.taskDescription
        firstTask.resume()
        secondTask.resume()
        await fulfillment(of: [started], timeout: 2)

        await controller.cancelInProgressDownload(firstDownload)

        XCTAssertNotEqual(firstTask.state, .running)
        XCTAssertEqual(secondTask.state, .running)
        await controller.cancelAllInProgressDownloads()
    }

    @MainActor
    func testFilteredCancellationLeavesOtherSessionTransfersRunning() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HangingDownloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(session: session)
        let started = expectation(description: "Both transfers started")
        started.expectedFulfillmentCount = 2
        HangingDownloadURLProtocol.didStart = { started.fulfill() }
        defer { HangingDownloadURLProtocol.didStart = nil }
        let firstURL = URL(string: "https://cancellation.test/first")!
        let secondURL = URL(string: "https://cancellation.test/second")!
        let first = session.dataTask(with: firstURL)
        let second = session.dataTask(with: secondURL)
        first.taskDescription = firstURL.absoluteString
        second.taskDescription = secondURL.absoluteString
        first.resume()
        second.resume()
        await fulfillment(of: [started], timeout: 2)

        await controller.cancelInProgressDownloads(matchingSourceURL: firstURL)
        XCTAssertNotEqual(first.state, .running)
        XCTAssertEqual(second.state, .running)
        await controller.cancelAllInProgressDownloads()
        XCTAssertNotEqual(second.state, .running)
    }

    func testMissingInstalledETagRequiresGETBeforePublishingRemoteETag() async throws {
        try await assertMissingInstalledETagRequiresGET(loadFailureCount: 0)
    }

    func testMetadataLoadFailureRequiresGETBeforePublishingRemoteETag() async throws {
        try await assertMissingInstalledETagRequiresGET(loadFailureCount: 1)
    }

    func testKnownEqualETagWithoutInstalledReceiptForcesGET() async throws {
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "swiftui-downloads-known-validator-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: temporaryDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let localA = Data("installed-a".utf8)
        let destination = temporaryDirectory.appendingPathComponent("payload.bin")
        try localA.write(to: destination)
        let metadataBacking = ValidatorMetadataBacking(
            metadata: DownloadMetadata(lastDownloadedETag: "remote-b"),
            loadFailureCount: 0
        )
        let download = Downloadable(
            url: URL(string: "https://swiftui-downloads-known-validator.test/payload.bin")!,
            name: "Known Installed Validator",
            localDestination: destination,
            metadataStore: ValidatorMetadataStore(backing: metadataBacking)
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ETagOnlyHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let attemptExecutor = SuccessfulRemoteAttemptExecutor(
            etag: "unexpected-replacement"
        )
        let controller = DownloadController(
            session: session,
            attemptExecutor: { download, session in
                try await attemptExecutor.execute(download: download, session: session)
            }
        )

        await controller.ensureDownloaded(download: download)

        let replacementCount = await attemptExecutor.count()
        XCTAssertEqual(replacementCount, 1)
        XCTAssertEqual(
            try Data(contentsOf: destination),
            Data("replacement-payload".utf8)
        )
        let installedETag = await MainActor.run { download.lastDownloadedETag }
        XCTAssertEqual(installedETag, "unexpected-replacement")
    }

    func testKnownEqualETagWithMatchingInstalledReceiptSkipsGET() async throws {
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "swiftui-downloads-known-receipt-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: temporaryDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let localA = Data("installed-a".utf8)
        let destination = temporaryDirectory.appendingPathComponent("payload.bin")
        try localA.write(to: destination)
        let metadataBacking = ValidatorMetadataBacking(loadFailureCount: 0)
        let url = URL(
            string: "https://swiftui-downloads-known-receipt.test/payload.bin"
        )!
        let metadataStore = ValidatorMetadataStore(backing: metadataBacking)
        let download = Downloadable(
            url: url,
            name: "Known Installed Receipt",
            localDestination: destination,
            metadataStore: metadataStore
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ETagOnlyHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let attemptExecutor = SuccessfulRemoteAttemptExecutor(
            etag: "unexpected-replacement"
        )
        let controller = DownloadController(
            session: session,
            attemptExecutor: { download, session in
                try await attemptExecutor.execute(download: download, session: session)
            }
        )

        await controller.finishDownload(download, etag: "remote-b")
        XCTAssertNotNil(
            try metadataStore.installedArtifactReceipt(
                sourceURL: url,
                destinationURL: destination
            )
        )

        await controller.ensureDownloaded(download: download)

        let replacementCount = await attemptExecutor.count()
        XCTAssertEqual(replacementCount, 0)
        XCTAssertEqual(try Data(contentsOf: destination), localA)
        let installedETag = await MainActor.run { download.lastDownloadedETag }
        XCTAssertEqual(installedETag, "remote-b")    }

    func testForeignReplacementInvalidatesReceiptAndForcesGET() async throws {
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "swiftui-downloads-foreign-replacement-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: temporaryDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let destination = temporaryDirectory.appendingPathComponent("payload.bin")
        try Data("installed-a".utf8).write(to: destination)
        let metadataBacking = ValidatorMetadataBacking(loadFailureCount: 0)
        let url = URL(
            string: "https://swiftui-downloads-foreign-replacement.test/payload.bin"
        )!
        let metadataStore = ValidatorMetadataStore(backing: metadataBacking)
        let originalDownload = Downloadable(
            url: url,
            name: "Original artifact",
            localDestination: destination,
            metadataStore: metadataStore
        )
        let setupSession = URLSession(configuration: .ephemeral)
        let setupController = DownloadController(session: setupSession)
        await setupController.finishDownload(originalDownload, etag: "remote-b")
        setupSession.invalidateAndCancel()

        try Data("foreign occupant".utf8).write(to: destination, options: .atomic)

        let replacementDownload = Downloadable(
            url: url,
            name: "Replacement artifact",
            localDestination: destination,
            metadataStore: metadataStore
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ETagOnlyHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let remoteB = Data("remote-b".utf8)
        let attemptExecutor = SuccessfulRemoteAttemptExecutor(
            etag: "remote-b",
            payload: remoteB
        )
        let controller = DownloadController(
            session: session,
            attemptExecutor: { download, session in
                try await attemptExecutor.execute(download: download, session: session)
            }
        )

        await controller.ensureDownloaded(download: replacementDownload)

        let replacementCount = await attemptExecutor.count()
        XCTAssertEqual(replacementCount, 1)
        XCTAssertEqual(try Data(contentsOf: destination), remoteB)
        XCTAssertNotNil(
            try metadataStore.installedArtifactReceipt(
                sourceURL: url,
                destinationURL: destination
            )
        )
    }

    func testReceiptForSameSourceDoesNotAuthorizeDifferentDestination() async throws {
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "swiftui-downloads-destination-receipt-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: temporaryDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let url = URL(
            string: "https://swiftui-downloads-destination-receipt.test/payload.bin"
        )!
        let firstDestination = temporaryDirectory.appendingPathComponent("first.bin")
        let secondDestination = temporaryDirectory.appendingPathComponent("second.bin")
        let installedBytes = Data("installed-a".utf8)
        try installedBytes.write(to: firstDestination)
        try installedBytes.write(to: secondDestination)
        let metadataStore = ValidatorMetadataStore(
            backing: ValidatorMetadataBacking(loadFailureCount: 0)
        )
        let firstDownload = Downloadable(
            url: url,
            name: "First destination",
            localDestination: firstDestination,
            metadataStore: metadataStore
        )
        let setupSession = URLSession(configuration: .ephemeral)
        let setupController = DownloadController(session: setupSession)
        await setupController.finishDownload(firstDownload, etag: "remote-b")
        setupSession.invalidateAndCancel()

        let secondDownload = Downloadable(
            url: url,
            name: "Second destination",
            localDestination: secondDestination,
            metadataStore: metadataStore
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ETagOnlyHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let remoteB = Data("remote-b".utf8)
        let attemptExecutor = SuccessfulRemoteAttemptExecutor(
            etag: "remote-b",
            payload: remoteB
        )
        let controller = DownloadController(
            session: session,
            attemptExecutor: { download, session in
                try await attemptExecutor.execute(download: download, session: session)
            }
        )

        await controller.ensureDownloaded(download: secondDownload)

        let replacementCount = await attemptExecutor.count()
        XCTAssertEqual(replacementCount, 1)
        XCTAssertEqual(try Data(contentsOf: secondDestination), remoteB)
        XCTAssertEqual(try Data(contentsOf: firstDestination), installedBytes)
    }

    func testProductionGETHandsResponseValidatorsToInstalledArtifact()
    async throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "swiftui-downloads-production-get-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: tempDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let destination = tempDirectory.appendingPathComponent("payload.bin")
        let download = Downloadable(
            url: URL(string: "https://swiftui-downloads-get.test/payload.bin")!,
            name: "Production GET Validators",
            localDestination: destination
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SuccessfulGETURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(session: session)

        await controller.download(download)

        let didComplete = try await download.awaitCompletionOrFailure()
        XCTAssertTrue(didComplete)
        XCTAssertEqual(
            try Data(contentsOf: destination),
            Data("get-response-payload".utf8)
        )
        let validators = await MainActor.run {
            (download.lastDownloadedETag, download.lastModifiedAt)
        }
        XCTAssertEqual(validators.0, "get-response-etag")
        XCTAssertEqual(
            validators.1,
            Date(timeIntervalSince1970: 1_924_992_000)
        )
        let receipt = try XCTUnwrap(
            download.metadataStore.installedArtifactReceipt(
                sourceURL: download.url,
                destinationURL: destination
            )
        )
        XCTAssertEqual(receipt.requestedSourceURL, download.url)
        XCTAssertEqual(receipt.finalResponseURL, download.url)
        XCTAssertEqual(receipt.destinationURL, destination.standardizedFileURL)
        XCTAssertEqual(
            receipt.byteCount,
            UInt64(Data("get-response-payload".utf8).count)
        )
        XCTAssertTrue(download.isReadyForImmediateLocalRead())
    }

    func testEqualValidatorsFromDifferentEffectiveResourceRequireGET() async throws {
        let installedURL = try XCTUnwrap(URL(string: "https://old.example.invalid/book"))
        let responseURL = try XCTUnwrap(URL(string: "https://new.example.invalid/book"))
        let result = try await checkEffectiveResource(installedURL: installedURL, responseURL: responseURL)

        XCTAssertEqual(result.methods, ["HEAD", "GET"])
        XCTAssertEqual(result.bytes, EffectiveValidatorURLProtocol.downloadedBytes)
        XCTAssertEqual(result.receipt.finalResponseURL, responseURL)
        XCTAssertEqual(result.metadata.lastDownloadedETag, "\"get-v2\"")
        XCTAssertEqual(result.metadata.lastModifiedAt, Date(timeIntervalSince1970: 784_115_377))
        XCTAssertNotNil(result.metadata.lastCheckedETagAt)
        XCTAssertFalse(result.failed)
    }

    func testEqualValidatorsFromSameEffectiveResourceSkipGETDespiteFragmentChange() async throws {
        let installedURL = try XCTUnwrap(URL(string: "https://cdn.example.invalid/book?edition=7#download"))
        let responseURL = try XCTUnwrap(URL(string: "https://cdn.example.invalid/book?edition=7#check"))
        let result = try await checkEffectiveResource(installedURL: installedURL, responseURL: responseURL)

        XCTAssertEqual(result.methods, ["HEAD"])
        XCTAssertEqual(result.bytes, Data("installed effective resource".utf8))
        XCTAssertEqual(result.receipt.finalResponseURL, installedURL)
        XCTAssertEqual(result.metadata.lastDownloadedETag, "\"shared-v1\"")
        XCTAssertNotNil(result.metadata.lastCheckedETagAt)
        XCTAssertFalse(result.failed)
    }

    func testEqualValidatorsDoNotHideAChangedEffectiveResourceQuery() async throws {
        let installedURL = try XCTUnwrap(URL(string: "https://cdn.example.invalid/book?edition=7"))
        let responseURL = try XCTUnwrap(URL(string: "https://cdn.example.invalid/book?edition=8"))
        let result = try await checkEffectiveResource(installedURL: installedURL, responseURL: responseURL)

        XCTAssertEqual(result.methods, ["HEAD", "GET"])
        XCTAssertEqual(result.bytes, EffectiveValidatorURLProtocol.downloadedBytes)
        XCTAssertEqual(result.receipt.finalResponseURL, responseURL)
        XCTAssertFalse(result.failed)
    }

    func testEqualValidatorsDoNotHideAChangedEffectiveResourcePath() async throws {
        let installedURL = try XCTUnwrap(URL(string: "https://cdn.example.invalid/archive%2Fbook?edition=7"))
        let responseURL = try XCTUnwrap(URL(string: "https://cdn.example.invalid/archive/book?edition=7"))
        let result = try await checkEffectiveResource(
            installedURL: installedURL, responseURL: responseURL, transferPolicy: .verbatim
        )

        XCTAssertEqual(result.methods, ["HEAD", "GET"])
        XCTAssertEqual(result.bytes, EffectiveValidatorURLProtocol.downloadedBytes)
        XCTAssertEqual(result.receipt.finalResponseURL, responseURL)
        XCTAssertFalse(result.failed)
    }

    func testFailedGETAfterEffectiveResourceChangesDoesNotAdoptHEADValidators() async throws {
        let installedURL = try XCTUnwrap(URL(string: "https://old.example.invalid/book"))
        let responseURL = try XCTUnwrap(URL(string: "https://new.example.invalid/book"))
        let result = try await checkEffectiveResource(
            installedURL: installedURL, responseURL: responseURL,
            headETag: "\"not-installed\"", headLastModified: "Sun, 06 Nov 1994 10:49:37 GMT",
            getStatus: 404
        )

        XCTAssertEqual(result.methods, ["HEAD", "GET"])
        XCTAssertEqual(result.bytes, Data("installed effective resource".utf8))
        XCTAssertEqual(result.receipt.finalResponseURL, installedURL)
        XCTAssertEqual(result.metadata.lastDownloadedETag, "\"shared-v1\"")
        XCTAssertEqual(result.metadata.lastModifiedAt, Date(timeIntervalSince1970: 784_111_777))
        XCTAssertNil(result.metadata.lastCheckedETagAt)
        XCTAssertTrue(result.failed)
    }

    func testAlreadyImportedSourceDoesNotRedownloadWhenItsStableRedirectHasNoRetainedReceipt() async throws {
        let id = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deleted-validator-source-" + id, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("import.bin")
        let suiteName = "deleted-validator-source-" + id
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let metadataStore = UserDefaultsDownloadableMetadataStore(
            userDefaults: defaults, metadataCacheNamespace: suiteName
        )
        let source = try XCTUnwrap(URL(string: "https://subscription.example.invalid/import/" + id))
        let effectiveURL = try XCTUnwrap(URL(string: "https://cdn.example.invalid/import"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EffectiveValidatorURLProtocol.self]
        let session = URLSession(configuration: configuration)
        EffectiveValidatorURLProtocol.register(.init(
            url: effectiveURL, headETag: "\"get-v2\"",
            headLastModified: "Sun, 06 Nov 1994 09:49:37 GMT", getStatus: 200
        ), for: source)
        defer {
            session.invalidateAndCancel()
            EffectiveValidatorURLProtocol.unregister(source)
        }

        let importState = DeletedValidatorSourceImport()
        func makeDownload() -> ImportableDownloadable {
            ImportableDownloadable(
                url: source, name: "Deleted source", localDestination: destination,
                deleteAfterImport: true, metadataStore: metadataStore,
                isImported: { await importState.hasImported() },
                importHandler: { file, _ in try await importState.recordImport(from: file) }
            )
        }

        let first = makeDownload()
        let initial = DownloadController(session: session)
        await initial.download(first)
        try await first.waitForDownloadMetadataPersistence()
        XCTAssertEqual(EffectiveValidatorURLProtocol.methods(for: source), ["GET"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertNil(try metadataStore.installedArtifactReceipt(sourceURL: source, destinationURL: destination))
        let initialMetadata = metadataStore.loadMetadata(sourceURL: source, destinationURL: destination)
        XCTAssertEqual(initialMetadata.lastDownloadedETag, "\"get-v2\"")
        XCTAssertNil(initialMetadata.lastCheckedETagAt)

        let successor = makeDownload()
        let freshController = DownloadController(session: session)
        await freshController.ensureDownloaded(download: successor)
        try await successor.waitForDownloadMetadataPersistence()

        XCTAssertEqual(EffectiveValidatorURLProtocol.methods(for: source), ["GET", "HEAD"])
        let importedPayloads = await importState.payloads
        XCTAssertEqual(importedPayloads, [EffectiveValidatorURLProtocol.downloadedBytes])
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertNil(try metadataStore.installedArtifactReceipt(sourceURL: source, destinationURL: destination))
        let refreshedMetadata = metadataStore.loadMetadata(sourceURL: source, destinationURL: destination)
        XCTAssertNotNil(refreshedMetadata.lastCheckedETagAt)
    }

    private struct EffectiveResourceCheck {
        let methods: [String]
        let bytes: Data
        let receipt: InstalledArtifactReceipt
        let metadata: DownloadMetadata
        let failed: Bool
    }

    private func checkEffectiveResource(
        installedURL: URL, responseURL: URL,
        headETag: String = "\"shared-v1\"",
        headLastModified: String = "Sun, 06 Nov 1994 08:49:37 GMT",
        getStatus: Int = 200,
        transferPolicy: DownloadTransferPolicy = .inferFromSourceURL
    ) async throws -> EffectiveResourceCheck {
        let id = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("validator-scope-" + id, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("book.bin")
        try Data("installed effective resource".utf8).write(to: destination)

        let suiteName = "validator-scope-" + id
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let metadataStore = UserDefaultsDownloadableMetadataStore(
            userDefaults: defaults, metadataCacheNamespace: suiteName
        )
        let suffix = transferPolicy == .verbatim ? ".br" : ""
        let source = try XCTUnwrap(URL(string: "https://subscription.example.invalid/book/" + id + suffix))
        let download = Downloadable(url: source, name: "Effective resource", localDestination: destination,
                                    metadataStore: metadataStore, transferPolicy: transferPolicy)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EffectiveValidatorURLProtocol.self]
        let session = URLSession(configuration: configuration)
        EffectiveValidatorURLProtocol.register(.init(
            url: responseURL, headETag: headETag, headLastModified: headLastModified, getStatus: getStatus
        ), for: source)
        defer {
            session.invalidateAndCancel()
            EffectiveValidatorURLProtocol.unregister(source)
        }

        let setup = DownloadController(session: session)
        await setup.finishDownload(download, etag: "\"shared-v1\"",
                                   remoteModifiedAt: Date(timeIntervalSince1970: 784_111_777),
                                   finalResponseURL: installedURL)
        let initialReceipt = try XCTUnwrap(
            metadataStore.installedArtifactReceipt(sourceURL: source, destinationURL: destination)
        )
        XCTAssertEqual(initialReceipt.finalResponseURL, installedURL)

        let controller = DownloadController(session: session)
        await controller.ensureDownloaded(download: download)
        try await download.waitForDownloadMetadataPersistence()

        let receipt = try XCTUnwrap(
            metadataStore.installedArtifactReceipt(sourceURL: source, destinationURL: destination)
        )
        return EffectiveResourceCheck(
            methods: EffectiveValidatorURLProtocol.methods(for: source),
            bytes: try Data(contentsOf: destination),
            receipt: receipt,
            metadata: metadataStore.loadMetadata(sourceURL: source, destinationURL: destination),
            failed: await MainActor.run { download.isFailed }
        )
    }

    func testSuccessfulLastModifiedReplacementAdvancesInstalledBaseline()
    async throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "swiftui-downloads-modified-success-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: tempDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let destination = tempDirectory.appendingPathComponent("payload.bin")
        try Data("installed-payload".utf8).write(to: destination)
        let download = Downloadable(
            url: URL(
                string: "https://swiftui-downloads-modified-success.test/payload.bin"
            )!,
            name: "Successful Modified Replacement",
            localDestination: destination
        )
        await download.waitForDownloadMetadata()
        await MainActor.run {
            download.lastDownloaded = Date(timeIntervalSince1970: 100)
            download.lastModifiedAt = Date(timeIntervalSince1970: 90)
            download.lastCheckedETagAt = nil
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LastModifiedOnlyHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let attemptExecutor = SuccessfulRemoteAttemptExecutor(
            lastModified: Date(timeIntervalSince1970: 1_924_992_000)
        )
        let controller = DownloadController(
            session: session,
            attemptExecutor: { download, session in
                try await attemptExecutor.execute(
                    download: download,
                    session: session
                )
            }
        )

        await controller.ensureDownloaded(download: download)
        let didComplete = try await download.awaitCompletionOrFailure()
        XCTAssertTrue(didComplete)
        let installedRemoteModifiedAt = await MainActor.run {
            download.lastModifiedAt
        }
        XCTAssertEqual(
            installedRemoteModifiedAt,
            Date(timeIntervalSince1970: 1_924_992_000)
        )
        XCTAssertEqual(
            try Data(contentsOf: destination),
            Data("replacement-payload".utf8)
        )

        let nextCheck = await controller.checkRemoteModification(for: download)
        guard case let .available(modified, _, _) = nextCheck else {
            return XCTFail("Expected a successful Last-Modified check")
        }
        XCTAssertFalse(modified)
    }

    func testFailedModifiedReplacementDoesNotAdvanceInstalledValidators()
    async throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "swiftui-downloads-modified-failure-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: tempDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let destination = tempDirectory.appendingPathComponent("payload.bin")
        try Data("installed-payload".utf8).write(to: destination)
        let download = Downloadable(
            url: URL(
                string: "https://swiftui-downloads-modified.test/payload.bin.br"
            )!,
            name: "Failed Modified Replacement",
            localDestination: destination
        )
        await download.waitForDownloadMetadata()
        let installedAt = Date(timeIntervalSince1970: 100)
        let installedModifiedAt = Date(timeIntervalSince1970: 90)
        await MainActor.run {
            download.lastDownloaded = installedAt
            download.lastModifiedAt = installedModifiedAt
            download.lastDownloadedETag = "installed-etag"
            download.lastCheckedETagAt = nil
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModifiedHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let attemptExecutor = EmptyCompressedRemoteAttemptExecutor()
        let controller = DownloadController(
            session: session,
            attemptExecutor: { download, session in
                try await attemptExecutor.execute(
                    download: download,
                    session: session
                )
            }
        )

        await controller.ensureDownloaded(download: download)
        let completed = try await download.awaitCompletionOrFailure()
        XCTAssertFalse(completed)

        let state = await MainActor.run {
            (
                download.lastDownloaded,
                download.lastModifiedAt,
                download.lastDownloadedETag
            )
        }
        XCTAssertEqual(state.0, installedAt)
        XCTAssertEqual(state.1, installedModifiedAt)
        XCTAssertEqual(state.2, "installed-etag")
        let failedCheckTimestamp = await MainActor.run {
            download.lastCheckedETagAt
        }
        XCTAssertNil(
            failedCheckTimestamp,
            "A failed replacement must remain immediately retry-eligible"
        )
        XCTAssertEqual(
            try Data(contentsOf: destination),
            Data("installed-payload".utf8)
        )

        await controller.ensureDownloaded(download: download)
        let retryAttemptCount = await attemptExecutor.count()
        let retryCheckTimestamp = await MainActor.run {
            download.lastCheckedETagAt
        }
        XCTAssertEqual(retryAttemptCount, 2)
        XCTAssertNil(retryCheckTimestamp)
    }

    func testInstalledValidatorsComeFromGETWhenHEADDiffers() async throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "swiftui-downloads-get-validators-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: tempDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let destination = tempDirectory.appendingPathComponent("payload.bin")
        try Data("installed-payload".utf8).write(to: destination)
        let download = Downloadable(
            url: URL(string: "https://swiftui-downloads-get-validators.test/payload.bin")!,
            name: "GET Validators",
            localDestination: destination
        )
        await download.waitForDownloadMetadata()
        await MainActor.run {
            download.lastDownloaded = Date(timeIntervalSince1970: 100)
            download.lastDownloadedETag = "installed-etag"
            download.lastCheckedETagAt = nil
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModifiedHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let getModifiedAt = Date(timeIntervalSince1970: 1_925_078_400)
        let attemptExecutor = SuccessfulRemoteAttemptExecutor(
            etag: "get-etag",
            lastModified: getModifiedAt
        )
        let controller = DownloadController(
            session: session,
            attemptExecutor: { download, session in
                try await attemptExecutor.execute(download: download, session: session)
            }
        )

        await controller.ensureDownloaded(download: download)

        let validators = await MainActor.run {
            (download.lastDownloadedETag, download.lastModifiedAt)
        }
        XCTAssertEqual(validators.0, "get-etag")
        XCTAssertEqual(validators.1, getModifiedAt)
    }

    func testSuccessfulGETWithoutETagClearsInstalledETag() async throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "swiftui-downloads-absent-get-etag-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: tempDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let destination = tempDirectory.appendingPathComponent("payload.bin")
        let download = Downloadable(
            url: URL(string: "https://swiftui-downloads-absent-get-etag.test/payload.bin")!,
            name: "Absent GET ETag",
            localDestination: destination
        )
        await download.waitForDownloadMetadata()
        await MainActor.run {
            download.lastDownloadedETag = "stale-etag"
            download.lastModifiedAt = Date(timeIntervalSince1970: 90)
        }

        let attemptExecutor = SuccessfulRemoteAttemptExecutor()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(
            session: session,
            attemptExecutor: { download, session in
                try await attemptExecutor.execute(download: download, session: session)
            }
        )

        await controller.download(download)

        let validators = await MainActor.run {
            (download.lastDownloadedETag, download.lastModifiedAt)
        }
        XCTAssertNil(validators.0)
        XCTAssertNil(validators.1)
    }

    func testBackgroundCancellationSettlesRemoteModificationCheck() async throws {
        let started = expectation(description: "HEAD started")
        let stopped = expectation(description: "HEAD cancelled by background drain")
        let settled = expectation(description: "HEAD caller settled")
        HangingDownloadURLProtocol.didStart = { started.fulfill() }
        HangingDownloadURLProtocol.didStop = { stopped.fulfill() }
        defer {
            HangingDownloadURLProtocol.didStart = nil
            HangingDownloadURLProtocol.didStop = nil
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HangingDownloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(session: session)
        let download = Downloadable(
            url: URL(string: "https://background-head.test/payload.bin")!,
            name: "Background HEAD",
            localDestination: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathComponent("payload.bin")
        )
        let check = Task {
            let result = await controller.checkRemoteModification(for: download)
            settled.fulfill()
            return result
        }
        await fulfillment(of: [started], timeout: 3)
        await controller.cancelLongRunningWorkForBackgrounding()
        await fulfillment(of: [stopped, settled], timeout: 3)
        // Always release the request even when the pre-fix drain fails to own it.
        check.cancel()
        let result = await check.value
        guard case .unavailable = result else {
            return XCTFail("A cancelled HEAD must not authorize remote metadata")
        }
    }

#if DEBUG
    func testOldBackgroundDrainPreservesForegroundSuccessorHEAD() async throws {
        let oldStarted = expectation(description: "old HEAD started")
        let successorStarted = expectation(description: "foreground successor HEAD started")
        let captured = expectation(description: "real background helper captured old owners")
        let oldStopped = expectation(description: "old HEAD physically cancelled")
        let oldSettled = expectation(description: "old HEAD caller settled")
        let gate = BackgroundHEADDrainGate()
        let stops = HEADRequestCounter()
        HangingDownloadURLProtocol.didStart = { oldStarted.fulfill() }
        HangingDownloadURLProtocol.didStop = {
            stops.recordRequest()
            oldStopped.fulfill()
        }
        defer {
            HangingDownloadURLProtocol.didStart = nil
            HangingDownloadURLProtocol.didStop = nil
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HangingDownloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(session: session)
        await Task { @DownloadActor in
            controller.backgroundDrainDidCaptureWork = {
                captured.fulfill()
                await gate.wait()
            }
        }.value
        let download = Downloadable(
            url: URL(string: "https://background-overlap.test/payload.bin")!,
            name: "Lifecycle overlap HEAD",
            localDestination: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathComponent("payload.bin")
        )
        let oldCheck = Task {
            let result = await controller.checkRemoteModification(for: download)
            oldSettled.fulfill()
            return result
        }
        defer { oldCheck.cancel() }
        await fulfillment(of: [oldStarted], timeout: 3)
        let background = Task { await controller.cancelLongRunningWorkForBackgrounding() }
        await fulfillment(of: [captured], timeout: 3)

        // Exercise the actual foreground admission while the old helper holds
        // its captured owners. Reuse the descriptor to require producer identity.
        await controller.resumeRecoverableDownloadsAfterForegrounding()
        HangingDownloadURLProtocol.didStart = { successorStarted.fulfill() }
        let successor = Task { await controller.checkRemoteModification(for: download) }
        defer { successor.cancel() }
        await fulfillment(of: [successorStarted], timeout: 3)
        await gate.release()
        await background.value
        await fulfillment(of: [oldStopped, oldSettled], timeout: 3)
        let oldResult = await oldCheck.value
        if case .available = oldResult {
            XCTFail("The captured old HEAD must drain without freshness authority")
        }
        XCTAssertEqual(stops.requestCount, 1, "Only the captured old producer may be cancelled")
        let remaining = await session.allTasks
        XCTAssertEqual(remaining.filter {
            $0.originalRequest?.url == download.url && $0.state == .running
        }.count, 1, "The foreground successor must survive completion of the old drain")

        let successorStopped = expectation(description: "successor cancelled by its own caller")
        HangingDownloadURLProtocol.didStop = { successorStopped.fulfill() }
        successor.cancel()
        let successorResult = await successor.value
        if case .available = successorResult {
            XCTFail("Explicit caller cancellation must still retire its own HEAD")
        }
        await fulfillment(of: [successorStopped], timeout: 3)
    }
#endif

    func testRemoteModificationCheckWaitsForBackgroundAdmissionToReopen() async throws {
        let requests = HEADRequestCounter()
        ModifiedHEADURLProtocol.didStart = { requests.recordRequest() }
        defer { ModifiedHEADURLProtocol.didStart = nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModifiedHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(session: session)
        let download = Downloadable(
            url: URL(string: "https://background-head.test/payload.bin")!,
            name: "Suspended HEAD",
            localDestination: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathComponent("payload.bin")
        )
        await controller.cancelLongRunningWorkForBackgrounding()
        let suspended = await controller.checkRemoteModification(for: download)
        if case .available = suspended {
            XCTFail("A paused controller must not perform a remote freshness check")
        }
        XCTAssertEqual(requests.requestCount, 0,
                       "Paused admission must prevent the network request itself")
        await controller.resumeRecoverableDownloadsAfterForegrounding()
        let resumed = await controller.checkRemoteModification(for: download)
        guard case .available(let modified, _, _) = resumed else {
            return XCTFail("Reopened admission must permit a fresh HEAD")
        }
        XCTAssertTrue(modified)
        XCTAssertEqual(requests.requestCount, 1)
    }

    func testCancellingOneRemoteModificationCheckPreservesAnotherCheck() async throws {
        let started = expectation(description: "both HEAD requests started")
        started.expectedFulfillmentCount = 2
        let stopped = expectation(description: "both HEAD requests eventually cancelled")
        stopped.expectedFulfillmentCount = 2
        HangingDownloadURLProtocol.didStart = { started.fulfill() }
        HangingDownloadURLProtocol.didStop = { stopped.fulfill() }
        defer {
            HangingDownloadURLProtocol.didStart = nil
            HangingDownloadURLProtocol.didStop = nil
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HangingDownloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(session: session)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = Downloadable(url: URL(string: "https://head-isolation.test/first")!,
                                 name: "First HEAD", localDestination: directory.appendingPathComponent("first"))
        let second = Downloadable(url: URL(string: "https://head-isolation.test/second")!,
                                  name: "Second HEAD", localDestination: directory.appendingPathComponent("second"))
        let firstCheck = Task { await controller.checkRemoteModification(for: first) }
        let secondCheck = Task { await controller.checkRemoteModification(for: second) }
        defer { firstCheck.cancel(); secondCheck.cancel() }
        await fulfillment(of: [started], timeout: 3)

        firstCheck.cancel()
        let firstResult = await firstCheck.value
        if case .available = firstResult { XCTFail("The cancelled caller must not receive freshness authority") }
        let remaining = await session.allTasks
        XCTAssertEqual(remaining.filter {
            $0.originalRequest?.url == second.url && $0.state == .running
        }.count, 1, "Cancelling one HEAD must preserve another caller's request")

        secondCheck.cancel()
        let secondResult = await secondCheck.value
        if case .available = secondResult { XCTFail("The second cancelled caller must not receive freshness authority") }
        await fulfillment(of: [stopped], timeout: 3)
    }

    func testUnavailableHEADDoesNotAdvanceSuccessfulCheckTimestamp() async throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "swiftui-downloads-head-unavailable-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: tempDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let destination = tempDirectory.appendingPathComponent("payload.bin")
        try Data("existing".utf8).write(to: destination)
        let download = Downloadable(
            url: URL(string: "https://swiftui-downloads-head.test/payload.bin")!,
            name: "Unavailable HEAD",
            localDestination: destination
        )
        let previousCheck = Date(timeIntervalSince1970: 123)
        await download.waitForDownloadMetadata()
        await MainActor.run {
            download.lastCheckedETagAt = previousCheck
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UnavailableHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(session: session)

        let result = await controller.checkRemoteModification(for: download)
        if case .unavailable = result {
            // Expected.
        } else {
            XCTFail("A non-success HEAD response must be unavailable")
        }
        await controller.ensureDownloaded(download: download)

        let recordedCheck = await MainActor.run { download.lastCheckedETagAt }
        XCTAssertEqual(recordedCheck, previousCheck)
    }

    func testCancellingControllerTaskCancelsUnderlyingURLSessionTask() async throws {
        let started = expectation(description: "request started")
        let stopped = expectation(description: "request cancelled")
        HangingDownloadURLProtocol.didStart = { started.fulfill() }
        HangingDownloadURLProtocol.didStop = { stopped.fulfill() }
        defer {
            HangingDownloadURLProtocol.didStart = nil
            HangingDownloadURLProtocol.didStop = nil
        }

        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "swiftui-downloads-parent-cancel-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: tempDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HangingDownloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(session: session)
        let download = Downloadable(
            url: URL(string: "https://swiftui-downloads-cancel.test/payload.bin")!,
            name: "Parent Cancellation",
            localDestination: tempDirectory.appendingPathComponent("payload.bin")
        )

        let operation = Task {
            await controller.download(download)
        }
        await fulfillment(of: [started], timeout: 2)
        operation.cancel()
        await operation.value
        await fulfillment(of: [stopped], timeout: 2)

        let state = await MainActor.run {
            (download.isFailed, download.isFinishedDownloading)
        }
        XCTAssertTrue(state.0)
        XCTAssertFalse(state.1)
    }

    func testInvalidateLocalArtifactsCancelsAndFencesOwnedTransfer() async throws {
        let started = expectation(description: "request started")
        let stopped = expectation(description: "request cancelled")
        HangingDownloadURLProtocol.didStart = { started.fulfill() }
        HangingDownloadURLProtocol.didStop = { stopped.fulfill() }
        defer {
            HangingDownloadURLProtocol.didStart = nil
            HangingDownloadURLProtocol.didStop = nil
        }

        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "swiftui-downloads-invalidate-owned-transfer-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: tempDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HangingDownloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let controller = DownloadController(session: session)
        let download = Downloadable(
            url: URL(string: "https://swiftui-downloads-invalidate.test/payload.bin")!,
            name: "Invalidate Owned Transfer",
            localDestination: tempDirectory.appendingPathComponent("payload.bin")
        )

        let operation = Task {
            await controller.download(download)
        }
        await fulfillment(of: [started], timeout: 2)

        try await controller.invalidateLocalArtifacts(for: download)
        await operation.value
        await fulfillment(of: [stopped], timeout: 2)

        let state = await MainActor.run {
            (
                controller.assuredDownloads.contains(download),
                controller.activeDownloads.contains(download),
                controller.finishedDownloads.contains(download),
                controller.failedDownloads.contains(download),
                download.isActive,
                download.isFinishedDownloading,
                download.isFinishedProcessing,
                download.isFailed,
                download.downloadProgress
            )
        }
        XCTAssertFalse(state.0)
        XCTAssertFalse(state.1)
        XCTAssertFalse(state.2)
        XCTAssertFalse(state.3)
        XCTAssertFalse(state.4)
        XCTAssertFalse(state.5)
        XCTAssertFalse(state.6)
        XCTAssertFalse(state.7)
        if case .uninitiated = state.8 {
            // The cancelled attempt did not republish terminal failure state.
        } else {
            XCTFail("An invalidated transfer must remain uninitiated")
        }
    }

    private func assertMissingInstalledETagRequiresGET(
        loadFailureCount: Int
    ) async throws {
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "swiftui-downloads-validator-authority-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: temporaryDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let localA = Data("installed-a".utf8)
        let remoteB = Data("remote-b".utf8)
        let destination = temporaryDirectory.appendingPathComponent("payload.bin")
        try localA.write(to: destination)
        let url = URL(string: "https://swiftui-downloads-validator.test/payload.bin")!
        let metadataBacking = ValidatorMetadataBacking(
            loadFailureCount: loadFailureCount
        )
        let download = Downloadable(
            url: url,
            name: "Unknown Installed Validator",
            localDestination: destination,
            metadataStore: ValidatorMetadataStore(backing: metadataBacking)
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ETagOnlyHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let attemptExecutor = SuccessfulRemoteAttemptExecutor(
            etag: "remote-b",
            payload: remoteB
        )
        let controller = DownloadController(
            session: session,
            attemptExecutor: { download, session in
                try await attemptExecutor.execute(download: download, session: session)
            }
        )

        await controller.ensureDownloaded(download: download)
        try await download.waitForDownloadMetadataPersistence()

        let replacementCount = await attemptExecutor.count()
        XCTAssertEqual(replacementCount, 1)
        XCTAssertEqual(try Data(contentsOf: destination), remoteB)

        let freshDownload = Downloadable(
            url: url,
            name: "Fresh Validator Reader",
            localDestination: destination,
            metadataStore: ValidatorMetadataStore(backing: metadataBacking)
        )
        await freshDownload.waitForDownloadMetadata()
        let freshInstalledETag = await MainActor.run {
            freshDownload.lastDownloadedETag
        }
        XCTAssertEqual(freshInstalledETag, "remote-b")

        let knownEqualResult = await controller.checkRemoteModification(
            for: freshDownload
        )
        guard case let .available(modified, _, etag) = knownEqualResult else {
            return XCTFail("Expected the known validator check to be available")
        }
        XCTAssertFalse(modified)
        XCTAssertEqual(etag, "remote-b")
        let countAfterKnownEqualCheck = await attemptExecutor.count()
        XCTAssertEqual(countAfterKnownEqualCheck, 1)
    }

    func testUpdatingOneDestinationDoesNotHideUpdateFromSameSourceOtherDestination()
    async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "swiftui-downloads-validator-destination-scope-" + UUID().uuidString,
                isDirectory: true
            )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "validator-destination-scope-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let source = try XCTUnwrap(
            URL(string: "https://swiftui-downloads-validator-scope.test/payload.bin")
        )
        let destinationA = root.appendingPathComponent("a.bin")
        let destinationB = root.appendingPathComponent("b.bin")
        try Data("installed-a".utf8).write(to: destinationA)
        try Data("installed-b-old".utf8).write(to: destinationB)

        let store = UserDefaultsDownloadableMetadataStore(
            userDefaults: defaults,
            metadataCacheNamespace: "shared-operation-store"
        )
        let first = Downloadable(
            url: source,
            name: "First destination",
            localDestination: destinationA,
            metadataStore: store
        )
        let second = Downloadable(
            url: source,
            name: "Second destination",
            localDestination: destinationB,
            metadataStore: store
        )
        let setupSession = URLSession(configuration: .ephemeral)
        let setupController = DownloadController(session: setupSession)
        await setupController.finishDownload(first, etag: "remote-a")
        await setupController.finishDownload(second, etag: "remote-old")
        // Replace A through a real transfer; finishing an already completed
        // installed artifact is deliberately a no-op.
        let remoteB = Data("remote-b".utf8)
        let firstUpdate = SuccessfulRemoteAttemptExecutor(
            etag: "remote-b",
            payload: remoteB
        )
        let updateController = DownloadController(
            session: setupSession,
            attemptExecutor: { download, session in
                try await firstUpdate.execute(download: download, session: session)
            }
        )
        await updateController.download(first)
        try await first.waitForDownloadMetadataPersistence()
        try await second.waitForDownloadMetadataPersistence()
        setupSession.invalidateAndCancel()

        let validators = await MainActor.run {
            (first.lastDownloadedETag, second.lastDownloadedETag)
        }
        XCTAssertEqual(validators.0, "remote-b")
        XCTAssertEqual(validators.1, "remote-old")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ETagOnlyHEADURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let attemptExecutor = SuccessfulRemoteAttemptExecutor(
            etag: "remote-b",
            payload: remoteB
        )
        let controller = DownloadController(
            session: session,
            attemptExecutor: { download, session in
                try await attemptExecutor.execute(
                    download: download,
                    session: session
                )
            }
        )

        await controller.ensureDownloaded(download: second)

        let attemptCount = await attemptExecutor.count()
        XCTAssertEqual(attemptCount, 1)
        XCTAssertEqual(try Data(contentsOf: destinationB), remoteB)
        XCTAssertEqual(try Data(contentsOf: destinationA), remoteB)
        let secondETag = await MainActor.run { second.lastDownloadedETag }
        XCTAssertEqual(secondETag, "remote-b")
    }

}
