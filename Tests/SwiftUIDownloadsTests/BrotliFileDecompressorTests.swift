import Compression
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

        try BrotliFileDecompressor.decompressFile(at: compressedURL, to: decompressedURL)

        let result = try Data(contentsOf: decompressedURL)
        XCTAssertEqual(result, sourcePayload)
    }

    func testDecompressFile_invalidDataThrows() throws {
        let compressedURL = temporaryDirectoryURL.appendingPathComponent("invalid.br")
        let decompressedURL = temporaryDirectoryURL.appendingPathComponent("output.bin")
        try Data("not brotli".utf8).write(to: compressedURL, options: .atomic)

        XCTAssertThrowsError(
            try BrotliFileDecompressor.decompressFile(at: compressedURL, to: decompressedURL)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: decompressedURL.path))
    }

    func testDecompressFile_emptyInputThrowsWithoutLeavingOutput() throws {
        let compressedURL = temporaryDirectoryURL.appendingPathComponent("empty.br")
        let decompressedURL = temporaryDirectoryURL.appendingPathComponent("empty.bin")
        try Data().write(to: compressedURL, options: .atomic)

        XCTAssertThrowsError(
            try BrotliFileDecompressor.decompressFile(at: compressedURL, to: decompressedURL)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: decompressedURL.path))
    }

    func testDecompressFile_validEmptyBrotliStreamProducesEmptyFile() throws {
        let compressedPayload = try Data().compressed(using: COMPRESSION_BROTLI)
        let compressedURL = temporaryDirectoryURL.appendingPathComponent("valid-empty.br")
        let decompressedURL = temporaryDirectoryURL.appendingPathComponent("valid-empty.bin")
        try compressedPayload.write(to: compressedURL, options: .atomic)

        try BrotliFileDecompressor.decompressFile(at: compressedURL, to: decompressedURL)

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
            try BrotliFileDecompressor.decompressFile(at: compressedURL, to: decompressedURL)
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

        try BrotliFileDecompressor.decompressFile(at: exactSrc, to: exactDst)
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

        try BrotliFileDecompressor.decompressFile(at: multiSrc, to: multiDst)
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
            try BrotliFileDecompressor.decompressFile(at: compressedURL, to: decompressedURL)
        }
        task.cancel()

        do {
            try await task.value
            XCTFail("Expected decompression to throw CancellationError")
        } catch is CancellationError {
            XCTAssertFalse(FileManager.default.fileExists(atPath: decompressedURL.path))
        }
    }
}
