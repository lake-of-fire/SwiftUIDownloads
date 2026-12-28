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

    func testTarArchiveExtractorHandlesUTF8PostNulRootDirAndDirectoryPayload() throws {
        func makeTarEntry(
            name: String,
            trailingNameByte: UInt8? = nil,
            size: Int,
            trailingSizeByte: UInt8? = nil,
            typeflag: UInt8,
            payload: Data = Data()
        ) -> Data {
            var header = Data(count: 512)
            let nameBytes = Array(name.utf8)
            header.replaceSubrange(0..<nameBytes.count, with: nameBytes)
            if let trailingNameByte, nameBytes.count + 1 < 100 {
                header[nameBytes.count] = 0
                header[nameBytes.count + 1] = trailingNameByte
            }
            let sizeBytes = Array(String(format: "%011o", size).utf8)
            header.replaceSubrange(124..<(124 + sizeBytes.count), with: sizeBytes)
            header[135] = 0
            if let trailingSizeByte {
                header[135] = 0
                // Place non-ASCII byte after NUL in a shorter octal field.
                let shortSize = Array(String(size, radix: 8).utf8)
                header.replaceSubrange(124..<136, with: repeatElement(UInt8(0), count: 12))
                header.replaceSubrange(124..<(124 + shortSize.count), with: shortSize)
                if 124 + shortSize.count + 1 < 136 {
                    header[124 + shortSize.count] = 0
                    header[124 + shortSize.count + 1] = trailingSizeByte
                }
            }
            header[156] = typeflag
            var entry = header
            entry.append(payload)
            let remainder = payload.count % 512
            if remainder != 0 {
                entry.append(Data(count: 512 - remainder))
            }
            return entry
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TarHardeningTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let utf8Payload = Data("辞書".utf8)
        let afterDirPayload = Data("after-dir".utf8)
        var archive = Data()
        archive.append(makeTarEntry(name: "./", size: 0, typeflag: UInt8(ascii: "5")))
        archive.append(makeTarEntry(name: "dir/", size: 5, typeflag: UInt8(ascii: "5"), payload: Data("12345".utf8)))
        archive.append(makeTarEntry(
            name: "日本語/辞書.txt",
            trailingNameByte: 0xFF,
            size: utf8Payload.count,
            trailingSizeByte: 0xFE,
            typeflag: UInt8(ascii: "0"),
            payload: utf8Payload
        ))
        archive.append(makeTarEntry(name: "after.txt", size: afterDirPayload.count, typeflag: UInt8(ascii: "0"), payload: afterDirPayload))
        archive.append(Data(count: 1024))

        let archiveURL = tempDir.appendingPathComponent("valid.tar")
        let destURL = tempDir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: destURL, withIntermediateDirectories: true)
        try archive.write(to: archiveURL)
        try TarArchiveExtractor.extract(archiveURL: archiveURL, to: destURL)
        XCTAssertEqual(try Data(contentsOf: destURL.appendingPathComponent("日本語/辞書.txt")), utf8Payload)
        XCTAssertEqual(try Data(contentsOf: destURL.appendingPathComponent("after.txt")), afterDirPayload)

        // Regular file targeting root directory must be rejected.
        var badRootFile = makeTarEntry(name: "./", size: 1, typeflag: UInt8(ascii: "0"), payload: Data("x".utf8))
        badRootFile.append(Data(count: 1024))
        let badRootURL = tempDir.appendingPathComponent("bad-root.tar")
        let badRootDest = tempDir.appendingPathComponent("bad-root-out", isDirectory: true)
        try FileManager.default.createDirectory(at: badRootDest, withIntermediateDirectories: true)
        try badRootFile.write(to: badRootURL)
        XCTAssertThrowsError(try TarArchiveExtractor.extract(archiveURL: badRootURL, to: badRootDest)) { error in
            guard case TarArchiveExtractorError.pathTraversalDetected = error else {
                return XCTFail("Expected pathTraversalDetected, got \(error)")
            }
        }

        // Pre-existing symlink at file destination must be replaced rather than followed.
        let outsideTarget = tempDir.appendingPathComponent("outside.txt")
        try Data("original".utf8).write(to: outsideTarget)
        let symlinkDest = tempDir.appendingPathComponent("symlink-out", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkDest, withIntermediateDirectories: true)
        let symlinkPath = symlinkDest.appendingPathComponent("target.txt")
        try FileManager.default.createSymbolicLink(at: symlinkPath, withDestinationURL: outsideTarget)
        var symlinkArchive = makeTarEntry(name: "target.txt", size: 3, typeflag: UInt8(ascii: "0"), payload: Data("new".utf8))
        symlinkArchive.append(Data(count: 1024))
        let symlinkArchiveURL = tempDir.appendingPathComponent("symlink.tar")
        try symlinkArchive.write(to: symlinkArchiveURL)
        try TarArchiveExtractor.extract(archiveURL: symlinkArchiveURL, to: symlinkDest)
        XCTAssertEqual(try Data(contentsOf: outsideTarget), Data("original".utf8))
        XCTAssertEqual(try Data(contentsOf: symlinkPath), Data("new".utf8))
        let attrs = try FileManager.default.attributesOfItem(atPath: symlinkPath.path)
        XCTAssertEqual(attrs[.type] as? FileAttributeType, .typeRegular)

        // Existing directory at regular-file target causes createFile failure -> invalidArchive.
        let dirConflictDest = tempDir.appendingPathComponent("dir-conflict-out", isDirectory: true)
        try FileManager.default.createDirectory(at: dirConflictDest.appendingPathComponent("target.txt"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try TarArchiveExtractor.extract(archiveURL: symlinkArchiveURL, to: dirConflictDest)) { error in
            guard case TarArchiveExtractorError.invalidArchive = error else {
                return XCTFail("Expected invalidArchive, got \(error)")
            }
        }
    }

    func testTarArchiveExtractorRejectsSymlinkedIntermediateDirectoryTraversal() throws {
        func makeTarEntry(name: String, typeflag: UInt8, payload: Data = Data()) -> Data {
            var header = Data(count: 512)
            let nameBytes = Array(name.utf8)
            header.replaceSubrange(0..<nameBytes.count, with: nameBytes)
            let sizeBytes = Array(String(format: "%011o", payload.count).utf8)
            header.replaceSubrange(124..<(124 + sizeBytes.count), with: sizeBytes)
            header[156] = typeflag
            var entry = header
            entry.append(payload)
            let remainder = payload.count % 512
            if remainder != 0 {
                entry.append(Data(count: 512 - remainder))
            }
            return entry
        }

        let fileManager = FileManager.default
        let tempDir = fileManager.temporaryDirectory
            .appendingPathComponent("TarSymlinkParentTests-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempDir) }

        let outsideDir = tempDir.appendingPathComponent("outside", isDirectory: true)
        let destDir = tempDir.appendingPathComponent("dest", isDirectory: true)
        try fileManager.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: destDir, withIntermediateDirectories: true)

        let secretURL = outsideDir.appendingPathComponent("secret.txt")
        try Data("original".utf8).write(to: secretURL)
        try fileManager.createSymbolicLink(at: destDir.appendingPathComponent("sub"), withDestinationURL: outsideDir)

        var fileArchive = makeTarEntry(name: "sub/secret.txt", typeflag: UInt8(ascii: "0"), payload: Data("overwritten".utf8))
        fileArchive.append(Data(count: 1024))
        let fileArchiveURL = tempDir.appendingPathComponent("file-traversal.tar")
        try fileArchive.write(to: fileArchiveURL)
        XCTAssertThrowsError(try TarArchiveExtractor.extract(archiveURL: fileArchiveURL, to: destDir)) { error in
            guard case TarArchiveExtractorError.pathTraversalDetected = error else {
                return XCTFail("Expected pathTraversalDetected, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: secretURL), Data("original".utf8))

        var dirArchive = makeTarEntry(name: "sub/nested/", typeflag: UInt8(ascii: "5"))
        dirArchive.append(Data(count: 1024))
        let dirArchiveURL = tempDir.appendingPathComponent("dir-traversal.tar")
        try dirArchive.write(to: dirArchiveURL)
        XCTAssertThrowsError(try TarArchiveExtractor.extract(archiveURL: dirArchiveURL, to: destDir)) { error in
            guard case TarArchiveExtractorError.pathTraversalDetected = error else {
                return XCTFail("Expected pathTraversalDetected, got \(error)")
            }
        }
        XCTAssertFalse(fileManager.fileExists(atPath: outsideDir.appendingPathComponent("nested").path))
    }
}
