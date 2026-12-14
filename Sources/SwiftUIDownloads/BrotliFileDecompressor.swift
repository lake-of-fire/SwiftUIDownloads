import Foundation
import Compression

enum BrotliFileDecompressionError: LocalizedError {
    case failedToCreateOutputFile(URL)
    case invalidBrotliData

    var errorDescription: String? {
        switch self {
        case .failedToCreateOutputFile(let url):
            return "Failed to create decompression output file at \(url.path)"
        case .invalidBrotliData:
            return "Invalid Brotli data"
        }
    }
}

/// Streams Brotli decompression from disk to disk using Apple's native `Compression` framework.
enum BrotliFileDecompressor {
    private static let inputChunkSize = 64 * 1024
    private static let outputChunkSize = 64 * 1024

    static func decompressFile(at sourceURL: URL, to destinationURL: URL) throws {
        try Task.checkCancellation()
        try createDestinationDirectory(for: destinationURL)
        guard FileManager.default.createFile(atPath: destinationURL.path, contents: nil) else {
            throw BrotliFileDecompressionError.failedToCreateOutputFile(destinationURL)
        }
        var didComplete = false
        defer {
            if !didComplete {
                try? FileManager.default.removeItem(at: destinationURL)
            }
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
        let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_BROTLI)
        guard initStatus != COMPRESSION_STATUS_ERROR else {
            throw BrotliFileDecompressionError.invalidBrotliData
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
                    throw BrotliFileDecompressionError.invalidBrotliData
                }
            case COMPRESSION_STATUS_END:
                if currentInputOffset < currentInputChunk.count {
                    throw BrotliFileDecompressionError.invalidBrotliData
                }
                if !reachedEOF,
                   let trailing = try inputHandle.read(upToCount: 1),
                   !trailing.isEmpty {
                    throw BrotliFileDecompressionError.invalidBrotliData
                }
                finished = true
            case COMPRESSION_STATUS_ERROR:
                throw BrotliFileDecompressionError.invalidBrotliData
            default:
                throw BrotliFileDecompressionError.invalidBrotliData
            }
        }
        didComplete = true
    }

    private static func createDestinationDirectory(for destinationURL: URL) throws {
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
    }
}
