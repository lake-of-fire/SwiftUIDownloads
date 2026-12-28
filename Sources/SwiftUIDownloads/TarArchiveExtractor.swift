import Foundation

public enum TarArchiveExtractorError: LocalizedError {
    case invalidArchive
    case pathTraversalDetected

    public var errorDescription: String? {
        switch self {
        case .invalidArchive:
            return "Invalid tar archive"
        case .pathTraversalDetected:
            return "Tar archive contains invalid path traversal entries"
        }
    }
}

public enum TarArchiveExtractor {
    private static let blockSize = 512
    private static let streamChunkSize = 64 * 1024

    public static func extract(archiveURL: URL, to destinationURL: URL) throws {
        let input = try FileHandle(forReadingFrom: archiveURL)
        defer { try? input.close() }

        while true {
            guard let header = try readExactly(blockSize, from: input, allowEOF: true) else {
                break
            }
            if header.allSatisfy({ $0 == 0 }) {
                break
            }

            guard let name = parseString(header, offset: 0, length: 100) else {
                throw TarArchiveExtractorError.invalidArchive
            }
            let prefix = parseString(header, offset: 345, length: 155)
            let fullName = [prefix, name]
                .compactMap { value in
                    guard let value, !value.isEmpty else { return nil }
                    return value
                }
                .joined(separator: "/")
            guard let sanitizedPath = sanitizedRelativePath(fullName) else {
                throw TarArchiveExtractorError.pathTraversalDetected
            }

            let size = try parseOctal(header, offset: 124, length: 12)
            let typeflag = header[156]
            let isDirectory = typeflag == 53
            let isRegularFile = typeflag == 0 || typeflag == 48

            switch sanitizedPath {
            case .rootDirectory:
                if isDirectory {
                    try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true)
                    if size > 0 {
                        try skipExactly(size, from: input)
                    }
                } else if isRegularFile {
                    throw TarArchiveExtractorError.pathTraversalDetected
                } else if size > 0 {
                    try skipExactly(size, from: input)
                }
            case .relative(let relativePath):
                let fileManager = FileManager.default
                try fileManager.createDirectory(at: destinationURL, withIntermediateDirectories: true)
                let canonicalDestination = destinationURL.resolvingSymlinksInPath().standardizedFileURL
                let canonicalPrefix = canonicalDestination.path.hasSuffix("/")
                    ? canonicalDestination.path
                    : canonicalDestination.path + "/"
                try validateNoSymlinkedAncestors(
                    relativePath: relativePath,
                    under: destinationURL,
                    canonicalDestination: canonicalDestination,
                    canonicalPrefix: canonicalPrefix,
                    isDirectory: isDirectory,
                    fileManager: fileManager
                )
                let outputURL = destinationURL.appendingPathComponent(relativePath, isDirectory: isDirectory)
                if isDirectory {
                    try fileManager.createDirectory(at: outputURL, withIntermediateDirectories: true)
                    if size > 0 {
                        try skipExactly(size, from: input)
                    }
                } else if isRegularFile {
                    let parentURL = outputURL.deletingLastPathComponent()
                    try fileManager.createDirectory(at: parentURL, withIntermediateDirectories: true)
                    if let attributes = try? fileManager.attributesOfItem(atPath: outputURL.path),
                       attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                        try fileManager.removeItem(at: outputURL)
                    }
                    guard fileManager.createFile(atPath: outputURL.path, contents: nil) else {
                        throw TarArchiveExtractorError.invalidArchive
                    }
                    let output = try FileHandle(forWritingTo: outputURL)
                    defer { try? output.close() }
                    try copyExactly(size, from: input, to: output)
                } else {
                    try skipExactly(size, from: input)
                }
            }

            let padding = paddingByteCount(forPayloadSize: size)
            if padding > 0 {
                try skipExactly(padding, from: input)
            }
        }
    }

    private static func validateNoSymlinkedAncestors(
        relativePath: String,
        under destinationURL: URL,
        canonicalDestination: URL,
        canonicalPrefix: String,
        isDirectory: Bool,
        fileManager: FileManager
    ) throws {
        let components = relativePath.split(separator: "/").map(String.init)
        guard !components.isEmpty else {
            throw TarArchiveExtractorError.pathTraversalDetected
        }
        var current = destinationURL
        for (index, component) in components.enumerated() {
            current.appendPathComponent(component)
            let isLast = index == components.count - 1
            if let attributes = try? fileManager.attributesOfItem(atPath: current.path),
               attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                if !isLast || isDirectory {
                    throw TarArchiveExtractorError.pathTraversalDetected
                }
            }
        }
        let checkURL = isDirectory
            ? destinationURL.appendingPathComponent(relativePath, isDirectory: true)
            : destinationURL.appendingPathComponent(relativePath, isDirectory: false).deletingLastPathComponent()
        let resolvedPath = checkURL.resolvingSymlinksInPath().standardizedFileURL.path
        if resolvedPath != canonicalDestination.path && !resolvedPath.hasPrefix(canonicalPrefix) {
            throw TarArchiveExtractorError.pathTraversalDetected
        }
    }

    private static func paddingByteCount(forPayloadSize payloadSize: Int) -> Int {
        guard payloadSize > 0 else { return 0 }
        let remainder = payloadSize % blockSize
        return remainder == 0 ? 0 : (blockSize - remainder)
    }

    private static func readExactly(
        _ byteCount: Int,
        from handle: FileHandle,
        allowEOF: Bool = false
    ) throws -> Data? {
        if byteCount == 0 {
            return Data()
        }

        var data = Data()
        data.reserveCapacity(byteCount)

        while data.count < byteCount {
            let remaining = byteCount - data.count
            guard let chunk = try handle.read(upToCount: remaining), !chunk.isEmpty else {
                if allowEOF && data.isEmpty {
                    return nil
                }
                throw TarArchiveExtractorError.invalidArchive
            }
            data.append(chunk)
        }

        return data
    }

    private static func copyExactly(_ byteCount: Int, from input: FileHandle, to output: FileHandle) throws {
        var remaining = byteCount
        while remaining > 0 {
            let chunkSize = min(streamChunkSize, remaining)
            guard let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty else {
                throw TarArchiveExtractorError.invalidArchive
            }
            try output.write(contentsOf: chunk)
            remaining -= chunk.count
        }
    }

    private static func skipExactly(_ byteCount: Int, from handle: FileHandle) throws {
        var remaining = byteCount
        while remaining > 0 {
            let chunkSize = min(streamChunkSize, remaining)
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                throw TarArchiveExtractorError.invalidArchive
            }
            remaining -= chunk.count
        }
    }

    private enum SanitizedTarPath {
        case rootDirectory
        case relative(String)
    }

    private static func parseString(_ header: Data, offset: Int, length: Int) -> String? {
        let slice = header[offset..<(offset + length)]
        let end = slice.firstIndex(of: 0) ?? slice.endIndex
        return String(bytes: slice[..<end], encoding: .utf8)
    }

    private static func parseOctal(_ header: Data, offset: Int, length: Int) throws -> Int {
        let slice = header[offset..<(offset + length)]
        let end = slice.firstIndex(of: 0) ?? slice.endIndex
        guard let raw = String(bytes: slice[..<end], encoding: .ascii) else {
            throw TarArchiveExtractorError.invalidArchive
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return 0
        }
        guard trimmed.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "7") }),
              let parsed = Int(trimmed, radix: 8),
              parsed >= 0 else {
            throw TarArchiveExtractorError.invalidArchive
        }
        return parsed
    }

    private static func sanitizedRelativePath(_ path: String) -> SanitizedTarPath? {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        guard !normalized.isEmpty, !normalized.hasPrefix("/") else { return nil }

        var sanitizedComponents: [String] = []
        for component in normalized.split(separator: "/", omittingEmptySubsequences: false) {
            if component.isEmpty || component == "." {
                continue
            }
            if component == ".." {
                return nil
            }
            sanitizedComponents.append(String(component))
        }

        if sanitizedComponents.isEmpty {
            return .rootDirectory
        }
        return .relative(sanitizedComponents.joined(separator: "/"))
    }
}
