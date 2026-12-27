import Foundation
import SwiftUI
import Combine
import BackgroundAssets
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif


struct ChecksumVerificationMarker: Codable {
    let schemaVersion: Int?
    let expectedChecksum: String
    let fileSize: UInt64
    let modificationTimeIntervalSince1970: TimeInterval
    let fileSystemNumber: UInt64?
    let fileSystemFileNumber: UInt64?
}

/// Final UI admission lost the artifact already validated by this processor.
/// This must preserve the replacement instead of entering checksum recovery.
struct DownloadFinalCompletionSourceChanged: LocalizedError {
    let url: URL
    var errorDescription: String? { "The installed download changed before completion: \(url.lastPathComponent)" }
}

struct ChecksumVerificationFileIdentity: Equatable, Sendable {
    let fileSize: UInt64
    let modificationTimeIntervalSince1970: TimeInterval
    let fileSystemNumber: UInt64?
    let fileSystemFileNumber: UInt64?
}

let checksumVerificationMarkerSchemaVersion = 2

func checksumVerificationFileIdentity(
    from fileAttributes: [FileAttributeKey: Any],
    allowingEmptyFile: Bool = false
) -> ChecksumVerificationFileIdentity? {
    let fileSize = (fileAttributes[.size] as? NSNumber)?.uint64Value ?? 0
    guard (allowingEmptyFile || fileSize > 0),
          let modificationDate = fileAttributes[.modificationDate] as? Date else {
        return nil
    }
    let rawFileSystemNumber = (fileAttributes[.systemNumber] as? NSNumber)?.uint64Value
#if DEBUG
    let fileSystemNumber = DownloadController.fileSystemNumberTransform?(rawFileSystemNumber)
        ?? rawFileSystemNumber
#else
    let fileSystemNumber = rawFileSystemNumber
#endif
    return ChecksumVerificationFileIdentity(
        fileSize: fileSize,
        modificationTimeIntervalSince1970: modificationDate.timeIntervalSince1970,
        fileSystemNumber: fileSystemNumber,
        fileSystemFileNumber: (fileAttributes[.systemFileNumber] as? NSNumber)?.uint64Value
    )
}

func checksumVerificationMarker(
    _ marker: ChecksumVerificationMarker,
    matches identity: ChecksumVerificationFileIdentity
) -> Bool {
    // Version-one markers used a one-second modification-time tolerance. They
    // cannot distinguish rapid same-size replacements, so conservatively
    // rehash once and replace them with a version-two marker.
    guard marker.schemaVersion == checksumVerificationMarkerSchemaVersion,
          let markerSystemNumber = marker.fileSystemNumber,
          let markerSystemFileNumber = marker.fileSystemFileNumber,
          let identitySystemNumber = identity.fileSystemNumber,
          let identitySystemFileNumber = identity.fileSystemFileNumber else {
        return false
    }
    return marker.fileSize == identity.fileSize
        && marker.modificationTimeIntervalSince1970
            == identity.modificationTimeIntervalSince1970
        && markerSystemNumber == identitySystemNumber
        && markerSystemFileNumber == identitySystemFileNumber
}

func sha1Checksum(for fileURL: URL) throws -> String {
    let fileHandle = try FileHandle(forReadingFrom: fileURL)
    defer { try? fileHandle.close() }

    let readObserver = DownloadController.checksumReadObserver
    var isFirstRead = true
    var hasher = Insecure.SHA1()
    while try autoreleasepool(invoking: {
        guard !Task.isCancelled else { return false }
        guard let data = try fileHandle.read(upToCount: 64 * 1024),
              !data.isEmpty else {
            return false
        }
        hasher.update(data: data)
        if isFirstRead {
            isFirstRead = false
            readObserver?()
        }
        return true
    }) {}

    try Task.checkCancellation()
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

func sha256Checksum(for fileURL: URL) throws -> String {
    let fileHandle = try FileHandle(forReadingFrom: fileURL)
    defer { try? fileHandle.close() }

    var hasher = SHA256()
    while try autoreleasepool(invoking: {
        guard !Task.isCancelled else { return false }
        guard let data = try fileHandle.read(upToCount: 64 * 1024),
              !data.isEmpty else {
            return false
        }
        hasher.update(data: data)
        return true
    }) {}

    try Task.checkCancellation()
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

func standardizedArtifactSourceURL(_ url: URL) -> URL {
    url.isFileURL ? url.standardizedFileURL : url.standardized
}

func installedArtifactReceipt(
    _ receipt: InstalledArtifactReceipt,
    matches identity: ChecksumVerificationFileIdentity,
    allowingFileSystemNumberDrift: Bool = false
) -> Bool {
    receipt.byteCount == identity.fileSize
        && receipt.modificationTimeIntervalSince1970
            == identity.modificationTimeIntervalSince1970
        && (allowingFileSystemNumberDrift
            || receipt.fileSystemNumber == identity.fileSystemNumber)
        && receipt.fileSystemFileNumber == identity.fileSystemFileNumber
}

enum InstalledArtifactReceiptValidationResult: Sendable {
    case missing
    case matched(InstalledArtifactReceipt)
    case mismatched
    case transientError(Error)

    var matchedReceipt: InstalledArtifactReceipt? {
        if case .matched(let receipt) = self {
            return receipt
        }
        return nil
    }

    var isMatched: Bool {
        matchedReceipt != nil
    }

    var isTransientError: Bool {
        if case .transientError = self {
            return true
        }
        return false
    }
}

func isMissingFileError(_ error: Error) -> Bool {
    let nsError = error as NSError
    if nsError.domain == NSCocoaErrorDomain,
       nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError {
        return true
    }
    if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOENT) {
        return true
    }
    if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
       underlying.domain == NSPOSIXErrorDomain,
       underlying.code == Int(ENOENT) {
        return true
    }
    return false
}

enum InstalledArtifactReceiptValidationError: LocalizedError {
    case missingOrInvalid(URL)

    var errorDescription: String? {
        switch self {
        case .missingOrInvalid(let url):
            return "The installed download at \(url.path) has no valid acquisition receipt."
        }
    }
}

struct InstalledArtifactReceiptPersistenceVerificationError: LocalizedError {
    let destination: URL

    var errorDescription: String? {
        "The installed-artifact receipt was not retained for \(destination.path)."
    }
}

public enum DownloadableChecksumVerificationError: LocalizedError, Equatable {
    case emptyFile(URL)
    case fileChangedDuringVerification(URL)
    case mismatch(expected: String, actual: String)

    public var requiresCleanRedownload: Bool {
        true
    }

    public var errorDescription: String? {
        switch self {
        case let .emptyFile(url):
            return "Cannot verify empty file at \(url.path)"
        case let .fileChangedDuringVerification(url):
            return "File changed while its checksum was being verified at \(url.path)"
        case let .mismatch(expected, actual):
            return "SHA-1 mismatch. Expected \(expected), got \(actual)"
        }
    }
}

struct DownloadLocalFileInspectionError: LocalizedError {
    let url: URL
    let underlyingError: Error

    var errorDescription: String? {
        "Unable to inspect local file at \(url.path): \(underlyingError.localizedDescription)"
    }
}

func inspectLocalFile<T>(
    at url: URL,
    preservingMissingFileError: Bool = true,
    _ operation: () throws -> T
) throws -> T {
    do {
        return try operation()
    } catch is CancellationError {
        throw CancellationError()
    } catch {
        if preservingMissingFileError && isMissingFileError(error) {
            throw error
        }
        throw DownloadLocalFileInspectionError(url: url, underlyingError: error)
    }
}

func localFileAttributes(
    at url: URL,
    preservingMissingFileError: Bool = true
) throws -> [FileAttributeKey: Any] {
    try inspectLocalFile(
        at: url,
        preservingMissingFileError: preservingMissingFileError
    ) {
        try FileManager.default.attributesOfItem(atPath: url.path)
    }
}

enum ChecksumRecoveryFileOwnership: Equatable {
    case absent
    case existing(ChecksumVerificationFileIdentity)
}

func checksumRecoveryFileOwnership(at url: URL) throws -> ChecksumRecoveryFileOwnership {
    let attributes: [FileAttributeKey: Any]
    do {
        attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    } catch {
        if isMissingFileError(error) {
            return .absent
        }
        throw DownloadLocalFileInspectionError(url: url, underlyingError: error)
    }
    // Recovery may legitimately discard an empty corrupt file. Its physical
    // identity still has to survive the status-publication suspension.
    guard let identity = checksumVerificationFileIdentity(from: attributes, allowingEmptyFile: true) else {
        throw DownloadLocalFileInspectionError(url: url, underlyingError: CocoaError(.fileReadCorruptFile))
    }
    return .existing(identity)
}

enum DownloadCompressedPayloadValidationError: LocalizedError {
    case emptyFile(URL)

    var errorDescription: String? {
        switch self {
        case let .emptyFile(url):
            return "The compressed download at \(url.path) is empty."
        }
    }
}

// TODO: Extract download state transitions + import handling into a small processor/state machine once behavior stabilizes.

@globalActor
public actor DownloadActor {
    public static let shared = DownloadActor()
}

func errorDescription(from error: Error) -> String {
    let nsError = error as NSError
    if let checksumError = error as? DownloadableChecksumVerificationError {
        return checksumError.localizedDescription
    } else if let installError = error as? URLResourceDownloadInstallError {
        return installError.localizedDescription
    } else if let httpError = error as? URLResourceDownloadHTTPError {
        return httpError.localizedDescription
    }
    if let urlError = error as? URLError {
        switch urlError.code {
        case .unknown:
            return "Unknown Error"
        case .cancelled:
            return "Request Cancelled"
        case .badURL:
            return "Bad URL"
        case .timedOut:
            return "Request Timed Out"
        case .unsupportedURL:
            return "Unsupported URL"
        case .cannotFindHost:
            return "Cannot Find Host"
        case .cannotConnectToHost:
            return "Cannot Connect To Host"
        case .networkConnectionLost:
            return "Network Connection Lost"
        case .dnsLookupFailed:
            return "DNS Lookup Failed"
        case .httpTooManyRedirects:
            return "Too Many Redirects"
        case .resourceUnavailable:
            return "Resource Unavailable"
        case .notConnectedToInternet:
            return "Not Connected To Internet"
        case .redirectToNonExistentLocation:
            return "Redirect To Non-Existent Location"
        case .badServerResponse:
            return "Bad Server Response"
        case .userCancelledAuthentication:
            return "User Cancelled Authentication"
        case .userAuthenticationRequired:
            return "User Authentication Required"
        case .zeroByteResource:
            return "Zero Byte Resource"
        case .cannotDecodeRawData:
            return "Cannot Decode Raw Data"
        case .cannotDecodeContentData:
            return "Cannot Decode Content Data"
        case .cannotParseResponse:
            return "Cannot Parse Response"
        case .appTransportSecurityRequiresSecureConnection:
            return "App Transport Security Requires Secure Connection"
        case .fileDoesNotExist:
            return "File Does Not Exist"
        case .fileIsDirectory:
            return "File Is Directory"
        case .noPermissionsToReadFile:
            return "No Permissions To Read File"
        case .dataLengthExceedsMaximum:
            return "Data Length Exceeds Maximum"
        default:
            return urlError.localizedDescription
        }
    } else if let posixError = error as? POSIXError {
        switch posixError.code {
        case .ENOSPC: // No space on device
            return "No space left on device."
        default:
            return posixError.localizedDescription
        }
    } else if let httpResponse = nsError.userInfo[NSUnderlyingErrorKey] as? HTTPURLResponse {
        let statusCode = httpResponse.statusCode
        let statusCodeString = HTTPURLResponse.localizedString(forStatusCode: statusCode)
        let responseBody = nsError.userInfo[NSLocalizedDescriptionKey] as? String ?? ""
        return "HTTP Status Code: \(statusCode) - \(statusCodeString)\nResponse Body: \(responseBody)"
    } else {
        return nsError.localizedDescription
    }
}

func requiresCleanChecksumRedownload(_ error: Error) -> Bool {
    (error as? DownloadableChecksumVerificationError)?
        .requiresCleanRedownload == true
}

extension Array where Element: Hashable {
    func removingDuplicates() -> [Element] {
        var addedDict = [Element: Bool]()

        return filter {
            addedDict.updateValue(true, forKey: $0) == nil
        }
    }

    mutating func removeDuplicates() {
        self = self.removingDuplicates()
    }
}

/// The canonical identity of one download operation.
///
/// Remote validators may be shared by source URL, but transfer ownership is
/// scoped to both the standardized source and installed destination.
public struct DownloadOperationKey: Hashable, Sendable {
    private static let taskDescriptionPrefix = "SwiftUIDownloads.DownloadOperationKey.v1."

    public let sourceURL: URL
    public let destinationURL: URL

    public init(sourceURL: URL, destinationURL: URL) {
        self.sourceURL = Self.standardizedSourceURL(sourceURL)
        self.destinationURL = destinationURL.absoluteURL.standardizedFileURL
    }

    static func standardizedSourceURL(_ sourceURL: URL) -> URL {
        sourceURL.isFileURL
            ? sourceURL.absoluteURL.standardizedFileURL
            : sourceURL.absoluteURL.standardized
    }

    /// A reversible representation used to associate URLSession tasks with
    /// their exact logical operation.
    public var taskDescription: String {
        let encodedSource = Data(sourceURL.absoluteString.utf8).base64EncodedString()
        let encodedDestination = Data(destinationURL.absoluteString.utf8).base64EncodedString()
        return Self.taskDescriptionPrefix + encodedSource + "." + encodedDestination
    }

    public init?(taskDescription: String) {
        guard taskDescription.hasPrefix(Self.taskDescriptionPrefix) else { return nil }
        let payload = taskDescription.dropFirst(Self.taskDescriptionPrefix.count)
        let components = payload.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard components.count == 2,
              let sourceData = Data(base64Encoded: String(components[0])),
              let destinationData = Data(base64Encoded: String(components[1])),
              let sourceString = String(data: sourceData, encoding: .utf8),
              let destinationString = String(data: destinationData, encoding: .utf8),
              let sourceURL = URL(string: sourceString),
              let destinationURL = URL(string: destinationString)
        else {
            return nil
        }
        self.init(sourceURL: sourceURL, destinationURL: destinationURL)
    }
}

public enum DownloadExecutionKind: Hashable, Sendable {
    case download
    case importable(
        deleteAfterImport: Bool,
        glossaryFTSEnabled: Bool,
        importOperationIdentifier: String?
    )
}

/// Controls interpretation of the delivered file bytes.
public enum DownloadTransferPolicy: Equatable, Sendable {
    /// Decode Brotli (.br) and XZ (.xz) archives based on the source URL.
    case inferFromSourceURL
    /// Install the delivered file without archive decompression.
    case verbatim
}

/// Immutable behavior that every descriptor sharing an operation key must
/// agree on. Display names are intentionally excluded so callers may rename a
/// download without creating a second operation.
public struct DownloadExecutionConfigurationSignature: Hashable, Sendable {
    public let mirrorURL: URL?
    public let localDestinationChecksum: String?
    public let preservedLocalArtifactDirectories: [URL]
    public let metadataCacheNamespace: String
    public let kind: DownloadExecutionKind
    public let decompressesBrotli: Bool
    public let decompressesXZ: Bool
    public let recoversLegacyBrotli: Bool

    public init(
        mirrorURL: URL?,
        localDestinationChecksum: String?,
        preservedLocalArtifactDirectories: Set<URL>,
        metadataCacheNamespace: String,
        kind: DownloadExecutionKind,
        decompressesBrotli: Bool = false,
        decompressesXZ: Bool = false,
        recoversLegacyBrotli: Bool = false
    ) {
        self.mirrorURL = mirrorURL.map(DownloadOperationKey.standardizedSourceURL)
        self.localDestinationChecksum = Self.normalizedOptionalString(
            localDestinationChecksum,
            lowercased: true
        )
        self.preservedLocalArtifactDirectories = Array(Set(
            preservedLocalArtifactDirectories.map {
                $0.absoluteURL.standardizedFileURL
            }
        )).sorted { $0.absoluteString < $1.absoluteString }
        self.metadataCacheNamespace = metadataCacheNamespace
        self.kind = kind
        self.decompressesBrotli = decompressesBrotli
        self.decompressesXZ = decompressesXZ
        self.recoversLegacyBrotli = recoversLegacyBrotli
    }

    static func normalizedOptionalString(
        _ value: String?,
        lowercased: Bool = false
    ) -> String? {
        guard let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalized.isEmpty else {
            return nil
        }
        return lowercased ? normalized.lowercased() : normalized
    }
}

public struct DownloadOperationConfigurationConflictError: LocalizedError, Sendable {
    public let operationKey: DownloadOperationKey
    public let admittedConfiguration: DownloadExecutionConfigurationSignature
    public let proposedConfiguration: DownloadExecutionConfigurationSignature

    public init(
        operationKey: DownloadOperationKey,
        admittedConfiguration: DownloadExecutionConfigurationSignature,
        proposedConfiguration: DownloadExecutionConfigurationSignature
    ) {
        self.operationKey = operationKey
        self.admittedConfiguration = admittedConfiguration
        self.proposedConfiguration = proposedConfiguration
    }

    public var errorDescription: String? {
        "A download is already registered for this source and destination with incompatible settings."
    }
}


final class DownloadDirectoryURLCache: @unchecked Sendable {
    static let shared = DownloadDirectoryURLCache()

    struct Key: Hashable {
        let directory: DownloadDirectory
        let configuredRoot: String?
        let testAppGroupPath: String?
    }

    private let lock = NSLock()
    private let appGroupContainerURLProvider: @Sendable (String) -> URL?
#if DEBUG
    private let usesXCTestAppGroupOverride: Bool
#endif
    private var resolvedURLs = [Key: URL]()
    private var appGroupContainerURLs = [String: URL]()
    private var documentsBaseURL: URL?
    private var appSupportBaseURL: URL?

    init(
        appGroupContainerURLProvider: @escaping @Sendable (String) -> URL? = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        },
        usesXCTestAppGroupOverride: Bool = true
    ) {
        self.appGroupContainerURLProvider = appGroupContainerURLProvider
#if DEBUG
        self.usesXCTestAppGroupOverride = usesXCTestAppGroupOverride
#endif
    }

#if DEBUG
    static let hasIsolatedUITestLaunchArg: Bool = ProcessInfo.processInfo.arguments.contains("--ui-test-isolated-data-root")
    static let isRunningXCTest: Bool = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || NSClassFromString("XCTestCase") != nil
        || NSClassFromString("XCTest.XCTestCase") != nil

    @inline(__always)
    static func envValue(_ name: UnsafePointer<CChar>) -> String? {
        guard let raw = getenv(name), raw[0] != 0 else { return nil }
        return String(cString: raw)
    }

    enum TestAppGroupResolutionError: Error, Equatable {
        case symlinkNotAllowed(String)
        case notADirectory(String)
        case invalidPID
    }

    static func resolveTestAppGroupPath(
        rawPath: String?,
        perPIDEnabled: Bool,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        fileManager: FileManager = .default
    ) throws -> String? {
        guard let rawPath, !rawPath.isEmpty else { return nil }
        guard perPIDEnabled else { return rawPath }
        guard pid > 0 else { throw TestAppGroupResolutionError.invalidPID }

        let baseURL = URL(fileURLWithPath: rawPath, isDirectory: true).standardizedFileURL
        if let attributes = try? fileManager.attributesOfItem(atPath: baseURL.path) {
            let type = attributes[.type] as? FileAttributeType
            if type == .typeSymbolicLink {
                throw TestAppGroupResolutionError.symlinkNotAllowed(baseURL.path)
            }
            guard type == .typeDirectory else {
                throw TestAppGroupResolutionError.notADirectory(baseURL.path)
            }
        } else {
            try fileManager.createDirectory(at: baseURL, withIntermediateDirectories: true)
            let attributes = try fileManager.attributesOfItem(atPath: baseURL.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw TestAppGroupResolutionError.notADirectory(baseURL.path)
            }
        }

        let resolvedBase = baseURL.resolvingSymlinksInPath().standardizedFileURL
        let pidComponent = "pid-\(pid)"
        let pidURL = resolvedBase.appendingPathComponent(pidComponent, isDirectory: true)

        if let attributes = try? fileManager.attributesOfItem(atPath: pidURL.path) {
            let type = attributes[.type] as? FileAttributeType
            if type == .typeSymbolicLink {
                throw TestAppGroupResolutionError.symlinkNotAllowed(pidURL.path)
            }
            guard type == .typeDirectory else {
                throw TestAppGroupResolutionError.notADirectory(pidURL.path)
            }
        } else {
            do {
                try fileManager.createDirectory(at: pidURL, withIntermediateDirectories: false)
            } catch {
                guard let attributes = try? fileManager.attributesOfItem(atPath: pidURL.path),
                      attributes[.type] as? FileAttributeType == .typeDirectory else {
                    throw error
                }
            }
        }

        let resolvedPID = pidURL.resolvingSymlinksInPath().standardizedFileURL
        guard resolvedPID == resolvedBase.appendingPathComponent(pidComponent).standardizedFileURL else {
            throw TestAppGroupResolutionError.symlinkNotAllowed(pidURL.path)
        }
        return resolvedPID.path
    }
#endif

    func resolvedURL(for directory: DownloadDirectory) -> URL {
#if DEBUG
        if Self.hasIsolatedUITestLaunchArg {
            do {
                if let isolatedURL = try directory.isolatedUITestDirectoryURL(
                    arguments: ProcessInfo.processInfo.arguments,
                    environment: ProcessInfo.processInfo.environment,
                    temporaryDirectory: FileManager.default.temporaryDirectory
                ) {
                    return isolatedURL
                }
            } catch {
                // A malformed isolated launch must never fall through to the
                // developer's shared download data or a stale test override.
                preconditionFailure("Invalid isolated UI-test download identity: \(error)")
            }
        }
        let configuredRoot = Self.envValue("JVIDS_MANABI_DATA_ROOT")
        // Opting out of XCTest's container must also bypass the test plan's
        // explicit app-group path so the injected provider owns resolution.
        let testAppGroupPath: String?
        if usesXCTestAppGroupOverride {
            do {
                testAppGroupPath = try Self.resolveTestAppGroupPath(
                    rawPath: Self.envValue("MANABI_TEST_APP_GROUP_DIR"),
                    perPIDEnabled: Self.envValue("MANABI_TEST_APP_GROUP_PER_PID") == "1"
                )
            } catch {
                preconditionFailure("Invalid MANABI_TEST_APP_GROUP_DIR per-PID directory: \(error)")
            }
        } else {
            testAppGroupPath = nil
        }
        let key = Key(
            directory: directory,
            configuredRoot: configuredRoot,
            testAppGroupPath: testAppGroupPath
        )
#else
        let key = Key(
            directory: directory,
            configuredRoot: nil,
            testAppGroupPath: nil
        )
#endif
        lock.lock()
        if let cached = resolvedURLs[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let (url, shouldCache) = computeURL(
            for: directory,
            configuredRoot: key.configuredRoot,
            testAppGroupPath: key.testAppGroupPath
        )
        if shouldCache {
            lock.lock()
            if resolvedURLs.count >= 128 {
                resolvedURLs.removeAll(keepingCapacity: true)
            }
            resolvedURLs[key] = url
            lock.unlock()
        }
        return url
    }

    private func fallbackUserDomainContainerURL(
        for searchPath: FileManager.SearchPathDirectory
    ) -> URL {
        lock.lock()
        if searchPath == .documentDirectory, let cached = documentsBaseURL {
            lock.unlock()
            return cached
        }
        if searchPath == .applicationSupportDirectory, let cached = appSupportBaseURL {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let resolved = FileManager.default.urls(for: searchPath, in: .userDomainMask).first!
        lock.lock()
        if searchPath == .documentDirectory {
            documentsBaseURL = resolved
        } else if searchPath == .applicationSupportDirectory {
            appSupportBaseURL = resolved
        }
        lock.unlock()
        return resolved
    }

    private func baseContainerURL(
        searchPath: FileManager.SearchPathDirectory,
        groupIdentifier: String?,
        testAppGroupPath: String?
    ) -> (url: URL, cacheable: Bool) {
#if DEBUG
        if groupIdentifier != nil {
            if let testAppGroupPath, !testAppGroupPath.isEmpty {
                return (URL(fileURLWithPath: testAppGroupPath, isDirectory: true), true)
            }
            if Self.isRunningXCTest && usesXCTestAppGroupOverride {
                return (DownloadDirectory.defaultProcessScopedTestAppGroupURL, true)
            }
        }
#endif
        if let groupIdentifier {
            lock.lock()
            let cachedContainer = appGroupContainerURLs[groupIdentifier]
            lock.unlock()
            if let cachedContainer {
                return (cachedContainer, true)
            }
            if let resolved = appGroupContainerURLProvider(groupIdentifier) {
                lock.lock()
                appGroupContainerURLs[groupIdentifier] = resolved
                lock.unlock()
                return (resolved, true)
            }
            return (fallbackUserDomainContainerURL(for: searchPath), false)
        }
        return (fallbackUserDomainContainerURL(for: searchPath), true)
    }

    private func computeURL(
        for directory: DownloadDirectory,
        configuredRoot: String?,
        testAppGroupPath: String?
    ) -> (url: URL, cacheable: Bool) {
#if DEBUG
        if let configuredRoot, !configuredRoot.isEmpty {
            var url = URL(fileURLWithPath: configuredRoot, isDirectory: true)
            switch directory {
            case .documents(let parentDirectoryName, let subdirectoryName, _),
                 .appSupport(let parentDirectoryName, let subdirectoryName, _):
                if let parentDirectoryName {
                    url.appendPathComponent(parentDirectoryName, isDirectory: true)
                }
                if let subdirectoryName {
                    url.appendPathComponent(subdirectoryName, isDirectory: true)
                }
            }
            return (url, true)
        }
#endif
        switch directory {
        case .documents(
            let parentDirectoryName,
            let subdirectoryName,
            let groupIdentifier
        ):
            let (containerURL, cacheable) = baseContainerURL(
                searchPath: .documentDirectory,
                groupIdentifier: groupIdentifier,
                testAppGroupPath: testAppGroupPath
            )
            var url = containerURL.appendingPathComponent("swiftui-downloads", isDirectory: true)
            if let parentDirectoryName {
                url = containerURL.appendingPathComponent(parentDirectoryName, isDirectory: true)
            }
            if let subdirectoryName {
                url = url.appendingPathComponent(subdirectoryName, isDirectory: true)
            }
            return (url, cacheable)

        case .appSupport(let parentDirectoryName, let subdirectoryName, let groupIdentifier):
            let (containerURL, cacheable) = baseContainerURL(
                searchPath: .applicationSupportDirectory,
                groupIdentifier: groupIdentifier,
                testAppGroupPath: testAppGroupPath
            )
            var url = containerURL
            if let parentDirectoryName {
                url = url.appendingPathComponent(parentDirectoryName, isDirectory: true)
            }
            if let subdirectoryName {
                url = url.appendingPathComponent(subdirectoryName, isDirectory: true)
            }
            return (url, cacheable)
        }
    }
}

public enum DownloadDirectory: Hashable, Sendable {
    case documents(
        parentDirectoryName: String?,
        subdirectoryName: String? = nil,
        groupIdentifier: String?
    )

    case appSupport(
        parentDirectoryName: String?,
        subdirectoryName: String? = nil,
        groupIdentifier: String?
    )

    public var directoryURL: URL {
        DownloadDirectoryURLCache.shared.resolvedURL(for: self)
    }

#if DEBUG
    enum IsolatedUITestDirectoryError: Error {
        case invalidRunID
    }

    /// Resolve inside the launched app, whose sandbox temp directory differs
    /// from the XCTest runner's. Keep the existing Manabi isolated app-group
    /// layout without importing the application or creating any files here.
    func isolatedUITestDirectoryURL(
        arguments: [String],
        environment: [String: String],
        temporaryDirectory: URL
    ) throws -> URL? {
        guard arguments.contains("--ui-test-isolated-data-root") else { return nil }
        let parent: String?
        let child: String?
        let group: String?
        let defaultDirectory: String?
        switch self {
        case .documents(let parentDirectoryName, let subdirectoryName, let groupIdentifier):
            (parent, child, group) = (parentDirectoryName, subdirectoryName, groupIdentifier)
            defaultDirectory = "swiftui-downloads"
        case .appSupport(let parentDirectoryName, let subdirectoryName, let groupIdentifier):
            (parent, child, group) = (parentDirectoryName, subdirectoryName, groupIdentifier)
            defaultDirectory = nil
        }
        guard group != nil else { return nil }
        guard let runID = environment["MANABI_UI_TEST_DATA_ROOT_RUN_ID"],
              let parsed = UUID(uuidString: runID),
              parsed.uuidString.lowercased() == runID else {
            throw IsolatedUITestDirectoryError.invalidRunID
        }
        var url = temporaryDirectory
            .appendingPathComponent("ManabiReaderUITests", isDirectory: true)
            .appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent("app-group", isDirectory: true)
        if let directory = parent ?? defaultDirectory {
            url.appendPathComponent(directory, isDirectory: true)
        }
        if let child {
            url.appendPathComponent(child, isDirectory: true)
        }
        return url
    }

    fileprivate static var defaultProcessScopedTestAppGroupURL: URL {
        FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .appendingPathComponent(
                "manabi-reader-test-app-group-\(ProcessInfo.processInfo.processIdentifier)",
                isDirectory: true
            )
    }
#endif
}
