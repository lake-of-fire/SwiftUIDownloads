import Compression
import XCTest
@testable import SwiftUIDownloads

final class DataCompressionTests: XCTestCase {
    func testRoundTripPreservesData() throws {
        let source = Data("reader-compression-contract".utf8)

        let compressed = try source.compressed(using: COMPRESSION_LZFSE, pageSize: 8)

        XCTAssertEqual(
            try compressed.decompressed(from: COMPRESSION_LZFSE, pageSize: 7),
            source
        )
    }

    func testRoundTripPreservesNonZeroStartIndexDataSlices() throws {
        let padded = Data("prefix-reader-compression-slice-payload-suffix".utf8)
        let slice = padded[7..<(padded.count - 7)]
        XCTAssertGreaterThan(slice.startIndex, 0)

        let compressed = try slice.compressed(using: COMPRESSION_LZFSE, pageSize: 8)
        var paddedCompressed = Data([0xAA, 0xBB, 0xCC, 0xDD])
        paddedCompressed.append(compressed)
        paddedCompressed.append(contentsOf: [0xEE, 0xFF])
        let compressedSlice = paddedCompressed[4..<(paddedCompressed.count - 2)]
        XCTAssertGreaterThan(compressedSlice.startIndex, 0)

        let decompressed = try compressedSlice.decompressed(from: COMPRESSION_LZFSE, pageSize: 7)
        XCTAssertEqual(decompressed, Data(slice))

        let emptySlice = padded[5..<5]
        XCTAssertEqual(emptySlice.startIndex, 5)
        let emptyCompressed = try emptySlice.compressed(using: COMPRESSION_LZFSE, pageSize: 8)
        XCTAssertEqual(try emptyCompressed.decompressed(from: COMPRESSION_LZFSE, pageSize: 8), Data())
    }

    func testCompressionRejectsNonpositivePageSizes() {
        let source = Data("content".utf8)

        for pageSize in [0, -1] {
            XCTAssertThrowsError(try source.compressed(pageSize: pageSize)) { error in
                XCTAssertEqual(error as? DataCompressionError, .invalidPageSize(pageSize))
            }
        }
    }

    func testDecompressionRejectsNonpositivePageSizes() {
        let source = Data("content".utf8)

        for pageSize in [0, -1] {
            XCTAssertThrowsError(try source.decompressed(pageSize: pageSize)) { error in
                XCTAssertEqual(error as? DataCompressionError, .invalidPageSize(pageSize))
            }
        }
    }

    func testCompressionRejectsUnsupportedAlgorithm() {
        let unsupported = compression_algorithm(rawValue: UInt32.max)

        XCTAssertThrowsError(try Data().compressed(using: unsupported)) { error in
            XCTAssertEqual(error as? DataCompressionError, .unsupportedAlgorithm(unsupported))
        }
    }

    func testDecompressionRejectsUnsupportedAlgorithm() {
        let unsupported = compression_algorithm(rawValue: UInt32.max)

        XCTAssertThrowsError(try Data().decompressed(from: unsupported)) { error in
            XCTAssertEqual(error as? DataCompressionError, .unsupportedAlgorithm(unsupported))
        }
    }

    func testTarArchiveExtractorRejectsNegativeAndInvalidOctalSizes() throws {
        func makeTarWithSizeField(_ sizeString: String, payload: Data = Data()) -> Data {
            var header = Data(count: 512)
            let name = Data("file.txt".utf8)
            header.replaceSubrange(0..<name.count, with: name)
            let sizeBytes = Data(sizeString.utf8)
            header.replaceSubrange(124..<(124 + sizeBytes.count), with: sizeBytes)
            header[156] = UInt8(ascii: "0")
            var archive = header
            archive.append(payload)
            let remainder = payload.count % 512
            if remainder != 0 {
                archive.append(Data(count: 512 - remainder))
            }
            archive.append(Data(count: 1024))
            return archive
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TarOctalTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        for badSize in ["-1\0", "-00001\0", "abc\0", "888\0"] {
            let archiveURL = tempDir.appendingPathComponent("bad-\(UUID().uuidString).tar")
            let destURL = tempDir.appendingPathComponent("out-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: destURL, withIntermediateDirectories: true)
            try makeTarWithSizeField(badSize).write(to: archiveURL)
            XCTAssertThrowsError(try TarArchiveExtractor.extract(archiveURL: archiveURL, to: destURL)) { error in
                guard case TarArchiveExtractorError.invalidArchive = error else {
                    return XCTFail("Expected invalidArchive for size '\(badSize)', got \(error)")
                }
            }
        }

        let goodArchiveURL = tempDir.appendingPathComponent("good.tar")
        let goodDestURL = tempDir.appendingPathComponent("good-out", isDirectory: true)
        try FileManager.default.createDirectory(at: goodDestURL, withIntermediateDirectories: true)
        let payload = Data("hello".utf8)
        try makeTarWithSizeField("00000000005\0", payload: payload).write(to: goodArchiveURL)
        try TarArchiveExtractor.extract(archiveURL: goodArchiveURL, to: goodDestURL)
        XCTAssertEqual(try Data(contentsOf: goodDestURL.appendingPathComponent("file.txt")), payload)
    }
}
