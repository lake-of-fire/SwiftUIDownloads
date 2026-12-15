import Foundation
import Compression
import Brotli

enum DownloadCompressionFormat: String, Sendable {
    case brotli = "br"
    case lzma = "xz"

    init?(pathExtension: String) {
        self.init(rawValue: pathExtension.lowercased())
    }

    var pathExtension: String { rawValue }

    var compressionAlgorithm: compression_algorithm {
        switch self {
        case .brotli:
            return COMPRESSION_BROTLI
        case .lzma:
            return COMPRESSION_LZMA
        }
    }
}

enum DownloadDecompressionError: LocalizedError, Equatable {
    case failedToCreateOutputFile(URL)
    case invalidBrotliData
    case invalidLZMAData

    var errorDescription: String? {
        switch self {
        case .failedToCreateOutputFile(let url):
            return "Failed to create decompression output file at \(url.path)"
        case .invalidBrotliData:
            return "Invalid Brotli data"
        case .invalidLZMAData:
            return "Invalid LZMA data"
        }
    }

    static func invalidData(for format: DownloadCompressionFormat) -> Self {
        switch format {
        case .brotli:
            return .invalidBrotliData
        case .lzma:
            return .invalidLZMAData
        }
    }
}

/// Streams Brotli or LZMA (`.xz`) decompression from disk to disk using Apple's native `Compression` framework.
enum DownloadFileDecompressor {
    private static let inputChunkSize = 64 * 1024
    private static let outputChunkSize = 64 * 1024

    static func decompressFile(
        at sourceURL: URL,
        to destinationURL: URL,
        format: DownloadCompressionFormat = .brotli
    ) throws {
        try Task.checkCancellation()
        try createDestinationDirectory(for: destinationURL)
        guard FileManager.default.createFile(atPath: destinationURL.path, contents: nil) else {
            throw DownloadDecompressionError.failedToCreateOutputFile(destinationURL)
        }
        var didComplete = false
        defer {
            if !didComplete {
                try? FileManager.default.removeItem(at: destinationURL)
            }
        }

        if #unavailable(iOS 16.1, macOS 13.1), format == .brotli {
            // v4 supports older systems whose Compression framework lacks Brotli.
            try decompressLegacyBrotli(sourceURL: sourceURL, destinationURL: destinationURL)
            didComplete = true
            return
        }

        let inputHandle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? inputHandle.close() }
        let outputHandle = try FileHandle(forWritingTo: destinationURL)
        defer { try? outputHandle.close() }

        // `compression_stream` requires non-nil pointers even when `src_size`/`dst_size` is 0.
        let sentinelByte = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { sentinelByte.deallocate() }
        var stream = compression_stream(
            dst_ptr: sentinelByte,
            dst_size: 0,
            src_ptr: UnsafePointer(sentinelByte),
            src_size: 0,
            state: nil
        )
        let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, format.compressionAlgorithm)
        guard initStatus != COMPRESSION_STATUS_ERROR else {
            throw DownloadDecompressionError.invalidData(for: format)
        }
        defer { compression_stream_destroy(&stream) }

        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: outputChunkSize)
        defer { dstBuffer.deallocate() }

        var reachedEOF = false
        var finished = false
        var currentInputChunk = Data()
        var currentInputOffset = 0

        while !finished {
            try Task.checkCancellation()

            if currentInputOffset >= currentInputChunk.count && !reachedEOF {
                if let chunk = try inputHandle.read(upToCount: inputChunkSize), !chunk.isEmpty {
                    currentInputChunk = chunk
                    currentInputOffset = 0
                } else {
                    reachedEOF = true
                    currentInputChunk = Data()
                    currentInputOffset = 0
                }
            }

            let flags: Int32 = reachedEOF ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            stream.dst_ptr = dstBuffer
            stream.dst_size = outputChunkSize

            var consumed = 0
            let remaining = currentInputChunk.count - currentInputOffset
            let status: compression_status = currentInputChunk.withUnsafeBytes { rawBuffer in
                if remaining > 0, let base = rawBuffer.baseAddress {
                    stream.src_ptr = base.advanced(by: currentInputOffset).assumingMemoryBound(to: UInt8.self)
                    stream.src_size = remaining
                } else {
                    stream.src_ptr = UnsafePointer(sentinelByte)
                    stream.src_size = 0
                }
                let result = compression_stream_process(&stream, flags)
                consumed = remaining - stream.src_size
                currentInputOffset += consumed
                return result
            }

            let produced = outputChunkSize - stream.dst_size
            if produced > 0 {
                let outData = Data(bytesNoCopy: dstBuffer, count: produced, deallocator: .none)
                try outputHandle.write(contentsOf: outData)
            }

            switch status {
            case COMPRESSION_STATUS_OK:
                if produced == 0 && consumed == 0 && (reachedEOF || remaining > 0) {
                    throw DownloadDecompressionError.invalidData(for: format)
                }
            case COMPRESSION_STATUS_END:
                if currentInputOffset < currentInputChunk.count {
                    throw DownloadDecompressionError.invalidData(for: format)
                }
                if !reachedEOF,
                   let trailing = try inputHandle.read(upToCount: 1),
                   !trailing.isEmpty {
                    throw DownloadDecompressionError.invalidData(for: format)
                }
                finished = true
            default:
                throw DownloadDecompressionError.invalidData(for: format)
            }
        }
        didComplete = true
    }

    private static func decompressLegacyBrotli(sourceURL: URL, destinationURL: URL) throws {
        let inputHandle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? inputHandle.close() }

        let compressedData = NSMutableData()
        while true {
            try Task.checkCancellation()
            let chunk = try inputHandle.read(upToCount: inputChunkSize)
            guard let chunk, !chunk.isEmpty else { break }
            compressedData.append(chunk)
        }

        try Task.checkCancellation()
        guard let decompressedData = (compressedData as NSData).brotliDecompressed() else {
            throw DownloadDecompressionError.invalidBrotliData
        }
        try Task.checkCancellation()
        try decompressedData.write(to: destinationURL, options: .atomic)
    }

    private static func createDestinationDirectory(for destinationURL: URL) throws {
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
    }
}
