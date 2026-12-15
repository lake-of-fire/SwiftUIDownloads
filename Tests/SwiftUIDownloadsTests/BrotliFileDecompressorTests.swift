import Compression
import CryptoKit
import XCTest
@testable import SwiftUIDownloads

final class BrotliFileDecompressorTests: XCTestCase {
    private var temporaryDirectoryURL: URL!

    override func setUpWithError() throws {
        temporaryDirectoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftui-downloads-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectoryURL, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectoryURL, FileManager.default.fileExists(atPath: temporaryDirectoryURL.path) {
            try FileManager.default.removeItem(at: temporaryDirectoryURL)
        }
    }

    func testDecompressFile_streamedBrotliRoundTrip() throws {
        let sourcePayload = Data(repeating: 0xAB, count: 512 * 1024)
        let compressedPayload = try sourcePayload.compressed(using: COMPRESSION_BROTLI)

        let compressedURL = temporaryDirectoryURL.appendingPathComponent("payload.br")
        let decompressedURL = temporaryDirectoryURL.appendingPathComponent("payload.bin")
        try compressedPayload.write(to: compressedURL, options: .atomic)

        try DownloadFileDecompressor.decompressFile(at: compressedURL, to: decompressedURL)

        let result = try Data(contentsOf: decompressedURL)
        XCTAssertEqual(result, sourcePayload)
    }

    func testDecompressFile_invalidDataThrows() throws {
        let compressedURL = temporaryDirectoryURL.appendingPathComponent("invalid.br")
        let decompressedURL = temporaryDirectoryURL.appendingPathComponent("output.bin")
        try Data("not brotli".utf8).write(to: compressedURL, options: .atomic)

        XCTAssertThrowsError(
            try DownloadFileDecompressor.decompressFile(at: compressedURL, to: decompressedURL)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: decompressedURL.path))
    }

    func testDecompressFile_emptyInputThrowsWithoutLeavingOutput() throws {
        let compressedURL = temporaryDirectoryURL.appendingPathComponent("empty.br")
        let decompressedURL = temporaryDirectoryURL.appendingPathComponent("empty.bin")
        try Data().write(to: compressedURL, options: .atomic)

        XCTAssertThrowsError(
            try DownloadFileDecompressor.decompressFile(at: compressedURL, to: decompressedURL)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: decompressedURL.path))
    }

    func testDecompressFile_validEmptyBrotliStreamProducesEmptyFile() throws {
        let compressedPayload = try Data().compressed(using: COMPRESSION_BROTLI)
        let compressedURL = temporaryDirectoryURL.appendingPathComponent("valid-empty.br")
        let decompressedURL = temporaryDirectoryURL.appendingPathComponent("valid-empty.bin")
        try compressedPayload.write(to: compressedURL, options: .atomic)

        try DownloadFileDecompressor.decompressFile(at: compressedURL, to: decompressedURL)

        let result = try Data(contentsOf: decompressedURL)
        XCTAssertTrue(result.isEmpty)
    }

    func testDecompressFile_truncatedStreamThrowsAndCleansUpOutput() throws {
        // Pseudo-random incompressible bytes so compressed size spans multiple blocks.
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        let sourcePayload = Data((0..<(96 * 1024)).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: state >> 56)
        })
        let compressedPayload = try sourcePayload.compressed(using: COMPRESSION_BROTLI)
        let truncated = compressedPayload.prefix(max(1, compressedPayload.count / 2))

        let compressedURL = temporaryDirectoryURL.appendingPathComponent("truncated.br")
        let decompressedURL = temporaryDirectoryURL.appendingPathComponent("truncated.bin")
        try truncated.write(to: compressedURL, options: .atomic)

        XCTAssertThrowsError(
            try DownloadFileDecompressor.decompressFile(at: compressedURL, to: decompressedURL)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: decompressedURL.path))
    }

    func testDecompressFile_exactChunkBoundaryAndMultiChunkInput() throws {
        // Exact 64 KiB boundary payload
        let exactChunkPayload = Data(repeating: 0x5A, count: 64 * 1024)
        let exactCompressed = try exactChunkPayload.compressed(using: COMPRESSION_BROTLI)
        let exactSrc = temporaryDirectoryURL.appendingPathComponent("exact.br")
        let exactDst = temporaryDirectoryURL.appendingPathComponent("exact.bin")
        try exactCompressed.write(to: exactSrc, options: .atomic)

        try DownloadFileDecompressor.decompressFile(at: exactSrc, to: exactDst)
        XCTAssertEqual(try Data(contentsOf: exactDst), exactChunkPayload)

        // Incompressible payload whose compressed form exceeds the 64 KiB input chunk size
        var state: UInt64 = 0xCAFE_BABE_DEAD_BEEF
        let multiChunkPayload = Data((0..<(140 * 1024)).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: state >> 56)
        })
        let multiCompressed = try multiChunkPayload.compressed(using: COMPRESSION_BROTLI)
        XCTAssertGreaterThan(multiCompressed.count, 64 * 1024)
        let multiSrc = temporaryDirectoryURL.appendingPathComponent("multi.br")
        let multiDst = temporaryDirectoryURL.appendingPathComponent("multi.bin")
        try multiCompressed.write(to: multiSrc, options: .atomic)

        try DownloadFileDecompressor.decompressFile(at: multiSrc, to: multiDst)
        XCTAssertEqual(try Data(contentsOf: multiDst), multiChunkPayload)
    }

    func testDecompressFile_cancelledTaskThrowsBeforeWritingOutput() async throws {
        let sourcePayload = Data(repeating: 0xCD, count: 128 * 1024)
        let compressedPayload = try sourcePayload.compressed(using: COMPRESSION_BROTLI)

        let compressedURL = temporaryDirectoryURL.appendingPathComponent("cancelled.br")
        let decompressedURL = temporaryDirectoryURL.appendingPathComponent("cancelled.bin")
        try compressedPayload.write(to: compressedURL, options: .atomic)

        let task = Task {
            while !Task.isCancelled {
                await Task.yield()
            }
            try DownloadFileDecompressor.decompressFile(at: compressedURL, to: decompressedURL)
        }
        task.cancel()

        do {
            try await task.value
            XCTFail("Expected decompression to throw CancellationError")
        } catch is CancellationError {
            XCTAssertFalse(FileManager.default.fileExists(atPath: decompressedURL.path))
        }
    }

    func testDecompressFile_trailingGarbageBytesThrowsAndCleansUpOutput() throws {
        let sourcePayload = Data("hello brotli payload".utf8)
        var corrupted = try sourcePayload.compressed(using: COMPRESSION_BROTLI)
        corrupted.append(contentsOf: [0xDE, 0xAD, 0xBE, 0xEF])

        let compressedURL = temporaryDirectoryURL.appendingPathComponent("trailing-garbage.br")
        let decompressedURL = temporaryDirectoryURL.appendingPathComponent("trailing-garbage.bin")
        try corrupted.write(to: compressedURL, options: .atomic)

        XCTAssertThrowsError(
            try DownloadFileDecompressor.decompressFile(at: compressedURL, to: decompressedURL)
        ) { error in
            guard case DownloadDecompressionError.invalidBrotliData = error else {
                return XCTFail("Expected invalidBrotliData, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: decompressedURL.path))
    }

    func testDecompressFile_concatenatedBrotliStreamsThrowsAndCleansUpOutput() throws {
        let firstStream = try Data("first stream".utf8).compressed(using: COMPRESSION_BROTLI)
        let secondStream = try Data("second stream".utf8).compressed(using: COMPRESSION_BROTLI)
        var concatenated = firstStream
        concatenated.append(secondStream)

        let compressedURL = temporaryDirectoryURL.appendingPathComponent("concatenated.br")
        let decompressedURL = temporaryDirectoryURL.appendingPathComponent("concatenated.bin")
        try concatenated.write(to: compressedURL, options: .atomic)

        XCTAssertThrowsError(
            try DownloadFileDecompressor.decompressFile(at: compressedURL, to: decompressedURL)
        ) { error in
            guard case DownloadDecompressionError.invalidBrotliData = error else {
                return XCTFail("Expected invalidBrotliData, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: decompressedURL.path))

        // Also verify trailing bytes past the 64 KiB input chunk boundary are rejected.
        var state: UInt64 = 0x0123_4567_89AB_CDEF
        let multiChunkPayload = Data((0..<(140 * 1024)).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: state >> 56)
        })
        var multiConcatenated = try multiChunkPayload.compressed(using: COMPRESSION_BROTLI)
        XCTAssertGreaterThan(multiConcatenated.count, 64 * 1024)
        multiConcatenated.append(secondStream)

        let multiCompressedURL = temporaryDirectoryURL.appendingPathComponent("multi-concatenated.br")
        let multiDecompressedURL = temporaryDirectoryURL.appendingPathComponent("multi-concatenated.bin")
        try multiConcatenated.write(to: multiCompressedURL, options: .atomic)

        XCTAssertThrowsError(
            try DownloadFileDecompressor.decompressFile(at: multiCompressedURL, to: multiDecompressedURL)
        ) { error in
            guard case DownloadDecompressionError.invalidBrotliData = error else {
                return XCTFail("Expected invalidBrotliData, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: multiDecompressedURL.path))
    }

    func testDecompressFile_streamedLZMARoundTripAndRejection() throws {
        var state: UInt64 = 0x0F1E_2D3C_4B5A_6978
        let sourcePayload = Data((0..<(256 * 1024)).map { index in
            if index % 4 == 0 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
            }
            return UInt8(truncatingIfNeeded: state >> ((index % 4) * 8))
        })
        let compressedPayload = try sourcePayload.compressed(using: COMPRESSION_LZMA)

        let compressedURL = temporaryDirectoryURL.appendingPathComponent("payload.xz")
        let decompressedURL = temporaryDirectoryURL.appendingPathComponent("payload.bin")
        try compressedPayload.write(to: compressedURL, options: .atomic)

        try DownloadFileDecompressor.decompressFile(at: compressedURL, to: decompressedURL, format: .lzma)
        XCTAssertEqual(try Data(contentsOf: decompressedURL), sourcePayload)

        let invalidURL = temporaryDirectoryURL.appendingPathComponent("invalid.xz")
        let invalidOutURL = temporaryDirectoryURL.appendingPathComponent("invalid.bin")
        try Data("not xz".utf8).write(to: invalidURL, options: .atomic)
        XCTAssertThrowsError(
            try DownloadFileDecompressor.decompressFile(at: invalidURL, to: invalidOutURL, format: .lzma)
        ) { error in
            guard case DownloadDecompressionError.invalidLZMAData = error else {
                return XCTFail("Expected invalidLZMAData, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: invalidOutURL.path))

        var trailing = compressedPayload
        trailing.append(contentsOf: [0x01, 0x02, 0x03, 0x04])
        let trailingURL = temporaryDirectoryURL.appendingPathComponent("trailing.xz")
        let trailingOutURL = temporaryDirectoryURL.appendingPathComponent("trailing.bin")
        try trailing.write(to: trailingURL, options: .atomic)
        XCTAssertThrowsError(
            try DownloadFileDecompressor.decompressFile(at: trailingURL, to: trailingOutURL, format: .lzma)
        ) { error in
            guard case DownloadDecompressionError.invalidLZMAData = error else {
                return XCTFail("Expected invalidLZMAData, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: trailingOutURL.path))
    }

    func testVerbatimXZDeliveryPreservesBytesAndHasDistinctConfiguration() async throws {
        let source = temporaryDirectoryURL.appendingPathComponent("opaque.XZ")
        let destination = temporaryDirectoryURL.appendingPathComponent("book.epub")
        let bytes = Data("opaque publication".utf8)
        try bytes.write(to: source)
        let suite = "VerbatimXZTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsDownloadableMetadataStore(userDefaults: defaults, metadataCacheNamespace: suite)
        let raw = Downloadable(url: source, name: "Book", localDestination: destination,
                               metadataStore: store, transferPolicy: .verbatim)
        let inferred = Downloadable(url: source, name: "Archive", localDestination: destination, metadataStore: store)
        XCTAssertEqual(raw.id, inferred.id)
        XCTAssertNotEqual(raw.executionConfigurationSignature, inferred.executionConfigurationSignature)
        XCTAssertEqual(inferred.compressedFileURL.pathExtension, "xz")
        let controller = DownloadController()
        await controller.ensureDownloaded(download: raw)
        let finished = try await raw.awaitCompletionOrFailure()
        XCTAssertTrue(finished)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
    }

    @MainActor
    func testOfflineUpgradeRecoversCachedBrotliBeforeOrphanSweep() async throws {
        try await verifyArchiveUpgrade(corruptArchive: nil)
    }

    @MainActor
    func testDamagedBrotliRetriesWithXZ() async throws {
        try await verifyArchiveUpgrade(corruptArchive: Data("not brotli".utf8))
    }

    @MainActor
    func testWrongBrotliChecksumRetriesWithXZ() async throws {
        try await verifyArchiveUpgrade(corruptArchive: Data("old".utf8).compressed(using: COMPRESSION_BROTLI))
    }

    @MainActor
    private func verifyArchiveUpgrade(corruptArchive: Data?) async throws {
        let suite = "LegacyArchiveTests-\(UUID().uuidString)"
        let directory = DownloadDirectory.appSupport(parentDirectoryName: suite, groupIdentifier: nil)
        let root = directory.directoryURL
        guard root.lastPathComponent == suite else { return XCTFail("Expected an isolated download directory") }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsDownloadableMetadataStore(userDefaults: defaults, metadataCacheNamespace: suite)
        let remote = temporaryDirectoryURL.appendingPathComponent("dictionary.xz")
        let destination = root.appendingPathComponent("dictionary.realm")
        let legacy = destination.appendingPathExtension("br")
        let orphan = root.appendingPathComponent("unused.br")
        let payload = Data("Manabi dictionary fixture".utf8)
        let checksum = Insecure.SHA1.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        if let corruptArchive {
            try corruptArchive.write(to: legacy)
            try payload.compressed(using: COMPRESSION_LZMA).write(to: remote)
        } else {
            try payload.compressed(using: COMPRESSION_BROTLI).write(to: legacy)
        }
        try Data().write(to: orphan)
        let download = Downloadable(url: remote, name: suite, localDestination: destination,
                                    localDestinationChecksum: checksum, metadataStore: store, recoverLegacyBrotli: true)
        let plain = Downloadable(url: remote, name: suite, localDestination: destination,
                                 localDestinationChecksum: checksum, metadataStore: store)
        XCTAssertFalse(plain.hasProcessableLocalArtifact())
        XCTAssertNotEqual(download.executionConfigurationSignature, plain.executionConfigurationSignature)
        XCTAssertTrue(download.hasProcessableLocalArtifact())
        download.shouldCheckForUpdates = false
        let controller = DownloadController()
        await controller.ensureDownloaded(download: download, deletingOrphansIn: [directory])
        let finished = try await download.awaitCompletionOrFailure()
        XCTAssertTrue(finished)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertEqual(try Data(contentsOf: destination), payload)
        XCTAssertTrue(download.hasVerifiedLocalDestinationChecksumMarker())
        try await controller.deleteOrphanFiles(in: [directory], excluding: [download])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testChecksumPinnedInstallSurvivesArchiveFormatChange() async throws {
        // Generated with xz -6, using the same CRC64 and LZMA2 settings as the dictionary CDN.
        let payload = Data("Manabi dictionary fixture".utf8)
        let xz = try XCTUnwrap(Data(base64Encoded:
            "/Td6WFoAAATm1rRGBMAdGSEBFgAAAAAAAAAAAOnVhjYBABhNYW5hYmkgZGljdGlvbmFyeSBmaXh0dXJlAAAAAMsPcxSE1/iyAAE5GVGQaUoftvN9AQAAAAAEWVo="
        ))
        let brotli = try payload.compressed(using: COMPRESSION_BROTLI)
        let checksum = Insecure.SHA1.hash(data: payload)
            .map { String(format: "%02x", $0) }.joined()
        let suite = "DownloadMigrationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let metadataStore = UserDefaultsDownloadableMetadataStore(userDefaults: defaults)

        for (initial, replacement, bytes) in [("br", "xz", brotli), ("xz", "br", xz)] {
            let destination = temporaryDirectoryURL.appendingPathComponent("fixture-\(initial).realm")
            let remote = temporaryDirectoryURL.appendingPathComponent("remote.\(initial)")
            try bytes.write(to: remote)
            let missing = temporaryDirectoryURL.appendingPathComponent("missing.\(replacement)")
            for url in [remote, missing] {
                let download = Downloadable(
                    url: url,
                    name: "Dictionary fixture",
                    localDestination: destination,
                    localDestinationChecksum: checksum,
                    metadataStore: metadataStore
                )
                XCTAssertEqual(download.compressedFileURL.pathExtension, url.pathExtension)
                let controller = DownloadController()
                await controller.ensureDownloaded(download: download)
                let finished = try await download.awaitCompletionOrFailure()
                XCTAssertTrue(finished, "Failed to process \(url.lastPathComponent)")
                XCTAssertEqual(try Data(contentsOf: destination), payload)
                XCTAssertTrue(download.hasVerifiedLocalDestinationChecksumMarker())
            }
        }
    }

    func testLZMADecompressionConcurrencyGate_serializesConcurrentOperations() async throws {
        actor Tracker {
            var active = 0
            var peak = 0
            var secondStarted = false

            func enter(isSecond: Bool) {
                active += 1
                peak = max(peak, active)
                if isSecond {
                    secondStarted = true
                }
            }

            func leave() {
                active -= 1
            }
        }

        let gate = LZMADecompressionConcurrencyGate(maxConcurrent: 1)
        let tracker = Tracker()
        let firstEntered = AsyncStream<Void>.makeStream()
        let releaseFirst = AsyncStream<Void>.makeStream()

        let first = Task {
            try await gate.withPermit {
                await tracker.enter(isSecond: false)
                firstEntered.continuation.yield(())
                firstEntered.continuation.finish()
                for await _ in releaseFirst.stream { break }
                await tracker.leave()
            }
        }
        for await _ in firstEntered.stream { break }

        let second = Task {
            try await gate.withPermit {
                await tracker.enter(isSecond: true)
                await tracker.leave()
            }
        }

        for _ in 0..<10 {
            await Task.yield()
        }
        let secondStartedWhileFirstActive = await tracker.secondStarted
        XCTAssertFalse(secondStartedWhileFirstActive)

        releaseFirst.continuation.yield(())
        releaseFirst.continuation.finish()

        try await first.value
        try await second.value

        let peak = await tracker.peak
        let secondStartedAfterRelease = await tracker.secondStarted
        XCTAssertEqual(peak, 1)
        XCTAssertTrue(secondStartedAfterRelease)
    }

    func testLZMADecompressionConcurrencyGate_cancelsWaitingTaskWithoutBlocking() async throws {
        let gate = LZMADecompressionConcurrencyGate(maxConcurrent: 1)
        let enteredStream = AsyncStream<Void>.makeStream()
        let releaseStream = AsyncStream<Void>.makeStream()

        let holder = Task {
            try await gate.withPermit {
                enteredStream.continuation.yield(())
                enteredStream.continuation.finish()
                for await _ in releaseStream.stream { break }
            }
        }
        for await _ in enteredStream.stream { break }

        let waiter = Task {
            try await gate.withPermit {
                XCTFail("Cancelled waiter must not acquire permit")
            }
        }
        await Task.yield()
        waiter.cancel()

        do {
            try await waiter.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }

        releaseStream.continuation.yield(())
        releaseStream.continuation.finish()
        try await holder.value
    }

    func testLZMADecompressionConcurrencyGate_releasesPermitWhenOperationThrows() async throws {
        struct Boom: Error {}
        let gate = LZMADecompressionConcurrencyGate(maxConcurrent: 1)

        do {
            try await gate.withPermit {
                throw Boom()
            }
            XCTFail("Expected Boom")
        } catch is Boom {
            // Expected
        }

        let reacquired = try await gate.withPermit { 42 }
        XCTAssertEqual(reacquired, 42)
    }
}
